import Foundation
import MacDMModels
import MacDMTestSupport
import Testing
@testable import MacDMTorrent

// The fast extension (BEP 6) against a peer played by hand, and between two clients. The set for the
// published example is in StandardsTests.

private let fastBits: [UInt8] = [0, 0, 0, 0, 0, 0, 0, 0x04]
private let blockSize = 16_384

private func words(_ data: Data) -> [Int] {
    stride(from: 0, to: data.count, by: 4).map { start in data.dropFirst(start).prefix(4).reduce(0) { $0 << 8 | Int($1) } }
}

private func payload(_ words: Int...) -> Data { words.reduce(Data()) { $0 + ScriptedPeer.word(UInt32($1)) } }

private func greet(_ client: TestClient, _ fixture: TorrentFixture, _ number: Int = 1, reserved: [UInt8] = fastBits) async throws -> ScriptedPeer {
    let peer = ScriptedPeer.connect(toPort: try #require(client.client.portStatus.listening))
    try await peer.send(ScriptedPeer.handshake(infoHash: fixture.infoHash, peerID: "-XX0001-fastpeer\(1_000 + number)", reserved: reserved))
    let answer = try await peer.receive(exactly: 68)
    #expect(answer[27] & 0x04 == 0x04)
    return peer
}

private extension TorrentSession {
    /// Nobody is unchoked from now on, or everybody again.
    func setUploadSlots(_ count: Int) {
        limits.uploadSlots = count
        nextChoke = count == 0 ? .seconds(1_000_000_000) : .zero
    }

    var verifiedPieces: Set<Int> { Set(content?.picker.verified.indexes ?? []) }
}

struct FastExtensionTests {
    /// Typed from the tables of the standard.
    @Test func messagesOnTheWire() throws {
        let block = BlockRequest(piece: 0x0102, offset: 0x4000, length: 0x4000)
        let bytes: [(PeerMessage, [UInt8])] = [
            (.haveAll, [0, 0, 0, 1, 14]), (.haveNone, [0, 0, 0, 1, 15]),
            (.suggest(258), [0, 0, 0, 5, 13, 0, 0, 1, 2]), (.allowedFast(258), [0, 0, 0, 5, 17, 0, 0, 1, 2]),
            (.reject(block), [0, 0, 0, 13, 16, 0, 0, 1, 2, 0, 0, 0x40, 0, 0, 0, 0x40, 0]),
        ]
        for (message, wire) in bytes {
            #expect([UInt8](message.encoded) == wire)
            var parser = PeerMessageParser()
            parser.append(Data(wire))
            #expect(try parser.messages() == [message])
        }
        for bad: [UInt8] in [[0, 0, 0, 2, 14, 0], [0, 0, 0, 2, 15, 0], [0, 0, 0, 4, 13, 0, 0, 1], [0, 0, 0, 1, 16], [0, 0, 0, 6, 17, 0, 0, 0, 0, 0]] {
            var parser = PeerMessageParser()
            parser.append(Data(bad))
            #expect(throws: PeerProtocolError.self) { try parser.messages() }
        }
    }

    @Test func T48_chokedPeerIsServedItsAllowedPiecesAndRefusedTheRest() async throws {
        let fixture = TorrentFixture.single("fast.bin", size: 40 * 32_768, pieceLength: 32_768)
        let client = try TestClient(environment: noTracker)
        try await client.seed(fixture)
        let peer = try await greet(client, fixture)
        #expect(try await peer.receiveMessage()?.id == 14)
        // Never interested, so never unchoked.
        try await peer.send(ScriptedPeer.frame(15))
        var allowed: [Int] = []
        while allowed.count < 10 {
            guard let message = try await peer.receiveMessage() else { continue }
            #expect(message.id == 17)
            allowed.append(words(message.payload)[0])
        }
        #expect(allowed == AllowedFast.pieces(for: PeerAddress(host: "127.0.0.1", port: 1)!, infoHash: Digest20(fixture.infoHash)!, pieceCount: 40))
        // Twice each block and no more: then it is refused.
        for round in 0..<3 {
            for offset in [0, blockSize] {
                try await peer.send(ScriptedPeer.frame(6, payload(allowed[0], offset, blockSize)))
                let answer = try #require(await peer.receiveMessage())
                if round < 2 {
                    #expect(answer.id == 7 && answer.payload.dropFirst(8) == fixture.data(offset: Int64(allowed[0] * 32_768 + offset), length: blockSize))
                } else {
                    #expect(answer.id == 16 && answer.payload == payload(allowed[0], offset, blockSize))
                }
            }
        }
        let other = try #require((0..<40).first { !allowed.contains($0) })
        try await peer.send(ScriptedPeer.frame(6, payload(other, 0, blockSize)))
        let refusal = try #require(await peer.receiveMessage())
        #expect(refusal.id == 16 && refusal.payload == payload(other, 0, blockSize))
        await client.client.shutDown()
    }

    /// The set is made from the hash of the handshake, so each swarm of a hybrid torrent has its own.
    @Test(arguments: [false, true]) func T48_versionTwo(usesVersion1Hash: Bool) async throws {
        let fixture = TorrentFixture.version2("two.bin", [.init(["two.bin"], size: 40 * 32_768)], usesVersion1Hash ? .hybrid : .v2, pieceLength: 32_768)
        let client = try TestClient(environment: noTracker)
        try await client.seed(fixture)
        let peer = try await greet(client, fixture)
        #expect(try await peer.receiveMessage()?.id == 14)
        try await peer.send(ScriptedPeer.frame(15))
        var allowed: [Int] = []
        while allowed.count < 10 { if let message = try await peer.receiveMessage(), message.id == 17 { allowed.append(words(message.payload)[0]) } }
        let version2 = try #require(fixture.infoHashV2)
        let hash = try #require(Digest20(usesVersion1Hash ? fixture.infoHash : Data(version2.prefix(20))))
        #expect(allowed == AllowedFast.pieces(for: PeerAddress(host: "127.0.0.1", port: 1)!, infoHash: hash, pieceCount: 40))
        try await peer.send(ScriptedPeer.frame(6, payload(allowed[3], 0, blockSize)))
        let answer = try #require(await peer.receiveMessage())
        #expect(answer.id == 7 && answer.payload.dropFirst(8) == fixture.data(offset: Int64(allowed[3] * 32_768), length: blockSize))
        await client.client.shutDown()
    }

    /// Neither has a tracker of its own; the seeder never unchokes anybody at first.
    @Test func T48_twoClients() async throws {
        let fixture = TorrentFixture.single("two.bin", size: 40 * 32_768, pieceLength: 32_768)
        let seeder = try TestClient(environment: noTracker)
        let (seeding, _) = try await seeder.seed(fixture)
        let session = try #require(seeder.client.session(seeding.id))
        await session.setUploadSlots(0)
        let port = try #require(seeder.client.portStatus.listening)
        let leecher = try TestClient(environment: { $0.tracker = FakeTracker.peers { [port] } })
        let job = try await leecher.job(TorrentFixture.single("two.bin", size: 40 * 32_768, pieceLength: 32_768, trackers: [["http://127.0.0.1:9/a"]]))
        let log = EventLog(leecher.client.start(job, resume: false))
        let expected = AllowedFast.pieces(for: PeerAddress(host: "127.0.0.1", port: 1)!, infoHash: Digest20(fixture.infoHash)!, pieceCount: 40)
        await eventually { await leecher.client.session(job.id)?.verifiedPieces.count == 10 }
        try await Task.sleep(for: .milliseconds(500))
        #expect(await leecher.client.session(job.id)?.verifiedPieces == Set(expected))
        await session.setUploadSlots(4)
        let finished = try #require(await log.finish())
        #expect(fixture.matches(URL(filePath: finished.partPath)))
        await leecher.client.shutDown()
        await seeder.client.shutDown()
    }

    /// The clock stands still, so nothing here can come from a timeout.
    @Test func T48_rejectedRequestsGoToAnotherPeerAtOnce() async throws {
        let fixture = TorrentFixture.single("reject.bin", size: 60 * 16_384, pieceLength: 16_384, trackers: [["http://127.0.0.1:9/a"]])
        let client = try TestClient(clock: ManualClock(), environment: noTracker)
        let job = try await client.job(fixture)
        let log = EventLog(client.client.start(job, resume: false))
        // The port is open before the torrent takes part; until then callers are turned away.
        await eventually { await client.client.torrentSnapshot(job.id)?.phase == .downloading && client.client.portStatus.listening != nil }
        let refuser = try await greet(client, fixture, 1)
        try await refuser.send(ScriptedPeer.frame(14) + ScriptedPeer.frame(1))
        let refusing = Task {
            var refused: [Data] = []
            while let message = try? await refuser.receiveMessage() {
                guard message.id == 6 else { continue }
                refused.append(message.payload)
                try? await refuser.send(ScriptedPeer.frame(16, message.payload))
            }
            return refused
        }
        let server = try await greet(client, fixture, 2)
        try await server.send(ScriptedPeer.frame(14) + ScriptedPeer.frame(1))
        let serving = Task {
            while let message = try? await server.receiveMessage() {
                guard message.id == 6 else { continue }
                let request = words(message.payload)
                try? await server.send(ScriptedPeer.frame(7, message.payload.prefix(8) + fixture.data(offset: Int64(request[0] * 16_384 + request[1]), length: request[2])))
            }
        }
        let finished = try #require(await log.finish())
        #expect(fixture.matches(URL(filePath: finished.partPath)))
        await client.client.shutDown()
        let refused = await refusing.value
        // It was asked, and for no block twice while the refusal was fresh.
        #expect(!refused.isEmpty && Set(refused).count == refused.count)
        await serving.value
    }

    @Test func T48_allPiecesFromAPeerThatNeverUnchokes() async throws {
        let fixture = TorrentFixture.single("choked.bin", size: 20 * 16_384, pieceLength: 16_384)
        let client = try TestClient(environment: noTracker)
        let job = try await client.job(fixture)
        let log = EventLog(client.client.start(job, resume: false))
        // The port is open before the torrent takes part; until then callers are turned away.
        await eventually { await client.client.torrentSnapshot(job.id)?.phase == .downloading && client.client.portStatus.listening != nil }
        let peer = try await greet(client, fixture)
        // Suggests one that it has not allowed yet, then allows them, that one first.
        try await peer.send(ScriptedPeer.frame(14) + ScriptedPeer.frame(13, payload(17)) + ([17] + (0..<17) + [18, 19]).reduce(Data()) { $0 + ScriptedPeer.frame(17, payload($1)) })
        var asked: [Int] = []
        while asked.count < 20 {
            guard let message = try await peer.receiveMessage(), message.id == 6 else { continue }
            let request = words(message.payload)
            asked.append(request[0])
            try await peer.send(ScriptedPeer.frame(7, message.payload.prefix(8) + fixture.data(offset: Int64(request[0] * 16_384), length: request[2])))
        }
        #expect(asked.first == 17)
        try #require(await log.finish() != nil)
        await client.client.shutDown()
    }

    @Test func chokingAndCancellingAnswerEveryRequest() async throws {
        let fixture = TorrentFixture.single("answers.bin", size: 64 * 16_384, pieceLength: 16_384)
        // So slow that requests wait.
        let client = try TestClient({ $0.torrentUploadLimit = 20_000 }, environment: noTracker)
        let (job, _) = try await client.seed(fixture)
        let peer = try await greet(client, fixture)
        try await peer.send(ScriptedPeer.frame(15) + ScriptedPeer.frame(2))
        while try await peer.receiveMessage()?.id != 1 {}
        let blocks = (0..<30).map { payload($0, 0, blockSize) }
        for block in blocks { try await peer.send(ScriptedPeer.frame(6, block)) }
        try await peer.send(ScriptedPeer.frame(8, blocks[29]))
        var (served, rejected): (Set<Data>, Set<Data>) = ([], [])
        while rejected.isEmpty {
            guard let message = try await peer.receiveMessage() else { continue }
            if message.id == 7 { served.insert(message.payload.prefix(8)) }
            if message.id == 16 { rejected.insert(message.payload) }
        }
        #expect(rejected == [blocks[29]])
        // Not interested any more: choked at the next round, which is made to be now.
        let session = try #require(client.client.session(job.id))
        try await peer.send(ScriptedPeer.frame(3))
        await eventually {
            await session.setUploadSlots(4)
            return await session.firstUpload?.isUnchoked == false
        }
        let allowed = Set(AllowedFast.pieces(for: PeerAddress(host: "127.0.0.1", port: 1)!, infoHash: Digest20(fixture.infoHash)!, pieceCount: 64))
        // Everything is answered one way or the other; its allowed pieces still come.
        while served.count + rejected.count < 30 {
            guard let message = try await peer.receiveMessage() else { continue }
            if message.id == 7 { served.insert(message.payload.prefix(8)) }
            if message.id == 16 { rejected.insert(message.payload) }
        }
        #expect(rejected.allSatisfy { $0 == blocks[29] || !allowed.contains(words($0)[0]) } && rejected.count > 1)
        await client.client.shutDown()
    }

    @Test(arguments: [13, 14, 15, 16, 17] as [UInt8]) func messagesWithoutTheBitEndTheConnection(id: UInt8) async throws {
        let fixture = TorrentFixture.single("bit.bin", size: 100_000)
        let client = try TestClient(environment: noTracker)
        try await client.seed(fixture)
        let peer = try await greet(client, fixture, reserved: [UInt8](repeating: 0, count: 8))
        // A complete client without the extension sends its pieces in a bitfield.
        #expect(try await peer.receiveMessage()?.id == 5)
        try await peer.send(ScriptedPeer.frame(id, id == 16 ? payload(0, 0, blockSize) : id == 14 || id == 15 ? Data() : payload(0)))
        #expect(await peer.waitForClose(within: .seconds(30)))
        await client.client.shutDown()
    }

    @Test func nonsenseEndsTheConnection() async throws {
        let fixture = TorrentFixture.single("nonsense.bin", size: 100_000)
        let client = try TestClient(environment: noTracker)
        let job = try await client.job(fixture)
        _ = client.client.start(job, resume: false)
        // The port is open before the torrent takes part; until then callers are turned away.
        await eventually { await client.client.torrentSnapshot(job.id)?.phase == .downloading && client.client.portStatus.listening != nil }
        // Pieces that do not exist, and saying twice what it has.
        let bad = [ScriptedPeer.frame(17, payload(1)), ScriptedPeer.frame(13, payload(1)), ScriptedPeer.frame(16, payload(1, 0, blockSize)),
                   ScriptedPeer.frame(14) + ScriptedPeer.frame(15), ScriptedPeer.frame(15) + ScriptedPeer.frame(5, Data([0x80]))]
        for (index, bytes) in bad.enumerated() {
            let peer = try await greet(client, fixture, index)
            try await peer.send(bytes)
            #expect(await peer.waitForClose(within: .seconds(30)), "\(index)")
        }
        // Rejecting what was never asked, again and again.
        let peer = try await greet(client, fixture, 9)
        try? await peer.send((0..<600).reduce(Data()) { data, _ in data + ScriptedPeer.frame(16, payload(0, 0, blockSize)) })
        #expect(await peer.waitForClose(within: .seconds(30)))
        await client.client.shutDown()
    }

    @Test func aRefusedExclusivePieceGoesToSomebodyElse() throws {
        let geometry = PieceGeometry(try Metainfo(torrentFile: TorrentFixture.single("x", size: 4 * 16_384, pieceLength: 65_536).metainfo))
        var picker = PiecePicker(geometry: geometry, verified: Bitfield(count: 1), priorities: [0])
        let have = Bitfield(count: 1, filled: true)
        for _ in 0..<2 { picker.addSource(have) }
        for block in picker.pick(for: 1, have: have, count: 9) { _ = picker.receive(block, Data(count: block.length), from: 1) }
        picker.pieceFailed(0, excluding: nil)
        // Now it comes from one source. That one refuses a block: another gets the whole piece.
        let first = picker.pick(for: 1, have: have, count: 9)
        #expect(first.count == 4 && picker.pick(for: 2, have: have, count: 9).isEmpty)
        #expect({ picker.reject(first[2], of: 1) }())
        #expect(picker.pick(for: 2, have: have, count: 9).count == 4)
    }
}
