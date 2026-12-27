import Foundation
import MacDMModels
import MacDMTestSupport
import Synchronization
import Testing
@testable import MacDMTorrent

private func hex(_ data: some Sequence<UInt8>) -> String { data.map { String(format: "%02x", $0) }.joined() }

private func bytes(_ hex: String) -> [UInt8] {
    let digits = Array(hex.count % 2 == 0 ? hex : "0" + hex)
    return stride(from: 0, to: digits.count, by: 2).map { UInt8(String(digits[$0...($0 + 1)]), radix: 16)! }
}

private let protocolName = Data("BitTorrent protocol".utf8)
private let elsewhere = [["http://127.0.0.1:9/a"]]

// MARK: - Arithmetic and cipher

@Test func T33_modularExponentiationKnownValues() throws {
    let field = EncryptionHandshake.field
    #expect(field.power(UInt768(2), [0]) == UInt768(1))
    #expect(field.power(UInt768(2), []) == UInt768(1))
    #expect(field.power(UInt768(2), [1]) == UInt768(2))
    #expect(hex(field.power(UInt768(2), [0x02, 0xFF]).bigEndian) == "80" + String(repeating: "00", count: 95))
    // 2^768 modulo p is 2^768 - p, which is the complement of p plus one.
    let complement = "36f0255dde973dcb3b399d747f23e32ed6fdb1f77598338bfdf44159c4ec64ddaeb5f78671cbfb22106ae64c32c5bce4"
        + "cfd4f5920da0ebc8b01eca9292ae3dba1b7a4a899da181390bb3bd1659c5c9defffffffffff6fa9d"
    #expect(hex(field.power(UInt768(2), [0x03, 0x00]).bigEndian) == String(repeating: "0", count: 192 - complement.count) + complement)
    // Fermat: the modulus is prime. Its half is prime as well, and 2 generates the subgroup of that order.
    var exponent = field.modulus.bigEndian
    exponent[95] -= 1
    #expect(field.power(UInt768(2), exponent) == UInt768(1) && field.power(UInt768(3), exponent) == UInt768(1))
    #expect(MontgomeryField(modulus: UInt768(4)) == nil && MontgomeryField(modulus: UInt768(1)) == nil)
    #expect(UInt768(bigEndian: [UInt8](repeating: 0, count: 97)) == nil)
}

// Long computations: on the simulation queue, so that tests that wait for the network get the processor.
@Test @Simulation func T33_modularExponentiationAgainstPython() async throws {
    var random = SeededGenerator(state: 33)
    let prime = EncryptionHandshake.field.modulus.bigEndian
    func number(_ count: Int) -> [UInt8] { (0..<count).map { _ in .random(in: .min ... .max, using: &random) } }
    var cases: [(base: [UInt8], exponent: [UInt8], modulus: [UInt8])] = []
    for _ in 0..<150 { cases.append(([2], number(20), prime)) }
    for _ in 0..<100 { cases.append((number(96), number(20), prime)) }
    // Any odd modulus, so that carries at the top are met too.
    for index in 0..<100 {
        var modulus = number(index % 4 == 0 ? .random(in: 1...96, using: &random) : 96)
        modulus[modulus.count - 1] |= 1
        if index % 3 == 0 { modulus[0] = 0xFF }
        if modulus == [1] { modulus = [3] }
        cases.append((number(96), number(.random(in: 1...24, using: &random)), modulus))
    }
    cases.append(([UInt8](repeating: 0xFF, count: 96), number(96), [UInt8](repeating: 0xFF, count: 96)))
    cases.append(([UInt8](repeating: 0, count: 96), number(20), prime))
    let expected = try await EncryptionReference.run("power", cases.map { "[\"\(hex($0.base))\", \"\(hex($0.exponent))\", \"\(hex($0.modulus))\"]" })
    try #require(expected.count == cases.count)
    for (value, answer) in zip(cases, expected) {
        await Task.yield()
        let field = try #require(MontgomeryField(modulus: UInt768(bigEndian: value.modulus)!))
        #expect(field.power(UInt768(bigEndian: value.base)!, value.exponent) == UInt768(bigEndian: bytes(answer)))
    }
}

@Test func T33_rc4KnownVectors() throws {
    // RFC 6229, 40-bit and 128-bit keys, at offsets 0, 16 and 1024.
    let short = try #require(RC4(key: Data(bytes("0102030405")), discarding: 0))
    #expect(hex(short.apply(Data(count: 16))) == "b2396305f03dc027ccc3524a0a1118a8")
    #expect(hex(short.apply(Data(count: 16))) == "6982944f18fc82d589c403a47a0d0919")
    let late = try #require(RC4(key: Data(bytes("0102030405")), discarding: 1_024))
    #expect(hex(late.apply(Data(count: 16))) == "30abbcc7c20b01609f23ee2d5f6bb7df")
    let long = try #require(RC4(key: Data(bytes("0102030405060708090a0b0c0d0e0f10")), discarding: 0))
    #expect(hex(long.apply(Data(count: 16))) == "9ac7cc9a609d1ef7b2932899cde41b97")
    let classic = try #require(RC4(key: Data("Key".utf8), discarding: 0))
    // In pieces, the stream goes on where it was.
    #expect(hex(classic.apply(Data("Plain".utf8)) + classic.apply(Data()) + classic.apply(Data("text".utf8))) == "bbf316e8d940af0ad3")
}

// MARK: - Handshake

/// Hands `data` over in pieces and collects the answers.
private func feed(_ handshake: inout EncryptionHandshake, _ data: Data, _ random: inout SeededGenerator) throws -> Data {
    var rest = data
    var output = Data()
    while !rest.isEmpty {
        let count = min(rest.count, .random(in: 1...400, using: &random))
        output += try handshake.receive(Data(rest.prefix(count)))
        rest = Data(rest.dropFirst(count))
    }
    return output
}

// Long computations: on the simulation queue, so that tests that wait for the network get the processor.
@Test @Simulation func T33_everyHandshakeByteMatchesTheReference() async throws {
    struct Case: Encodable {
        var torrent, xa, xb, padA, padB, padC, padD, payload, dataA, dataB: String
        var provide, select: Int
    }
    var random = SeededGenerator(state: 1533)
    func data(_ count: Int) -> String { hex((0..<count).map { _ in UInt8.random(in: .min ... .max, using: &random) }) }
    func padding() -> String { data([0, 512, 1, .random(in: 0...512, using: &random)].randomElement(using: &random)!) }
    let cases = (0..<48).map { index in
        // A Swift initiator always offers RC4, so an offer of 1 is only of use to the receiver.
        let (provide, select) = [(3, 2), (2, 2), (3, 1), (1, 1)][index % 4]
        return Case(torrent: data(20), xa: data(20), xb: data(20), padA: padding(), padB: padding(), padC: padding(), padD: padding(),
                    payload: data([0, 68, 300][index % 3]), dataA: data(1_000), dataB: data(1_000), provide: provide, select: select)
    }
    let answers = try await EncryptionReference.run("vectors", cases.map { String(decoding: try JSONEncoder().encode($0), as: UTF8.self) })
    try #require(answers.count == cases.count)
    for (value, line) in zip(cases, answers) {
        await Task.yield()
        let expected = try JSONDecoder().decode([String: String].self, from: Data(line.utf8)).mapValues { Data(bytes($0)) }
        let message = { (name: String) in try #require(expected[name]) }
        let torrent = try #require(Digest20(hex: value.torrent))
        let method = EncryptionHandshake.Methods(rawValue: UInt32(value.select))

        if value.provide != 1 {
            var initiator = EncryptionHandshake(
                connectingTo: torrent, greeting: Data(bytes(value.payload)), allowsPlaintext: value.provide == 3,
                randomness: .init(exponent: bytes(value.xa), padding: Data(bytes(value.padA)), innerPadding: Data(bytes(value.padC))))
            #expect(try initiator.opening() == message("a1"))
            #expect(try feed(&initiator, message("b1"), &random) == message("a2"))
            #expect(try feed(&initiator, message("b2"), &random).isEmpty)
            let result = try #require(initiator.result)
            #expect(result.method == method && result.rest.isEmpty)
            if method == .rc4 {
                #expect(try result.outgoing.apply(Data(bytes(value.dataA))) == message("a3"))
                #expect(result.incoming.apply(try message("b3")) == Data(bytes(value.dataB)))
            }
        }
        // The receiver takes RC4 when it is offered.
        if value.provide != 3 || value.select == 2 {
            let others = (0..<5).map { Digest20(sha1: Data([$0])) }
            var receiver = EncryptionHandshake(
                acceptingFor: { others + [torrent] }, allowsPlaintext: value.provide != 2,
                randomness: .init(exponent: bytes(value.xb), padding: Data(bytes(value.padB)), innerPadding: Data(bytes(value.padD))))
            #expect(receiver.opening().isEmpty)
            #expect(try feed(&receiver, message("a1"), &random) == message("b1"))
            // Everything at once, with data right behind it.
            #expect(try receiver.receive(message("a2") + message("a3")) == message("b2"))
            let result = try #require(receiver.result)
            #expect(result.method == method && result.infoHash == torrent && result.initialPayload == value.payload.count / 2)
            let start = result.incoming.apply(Data(result.rest.prefix(result.initialPayload)))
            #expect(start == Data(bytes(value.payload)))
            let after = Data(result.rest.dropFirst(result.initialPayload))
            #expect((method == .rc4 ? result.incoming.apply(after) : after) == Data(bytes(value.dataA)))
            if method == .rc4 { #expect(try result.outgoing.apply(Data(bytes(value.dataB))) == message("b3")) }
        }
    }
}

@Test func T34_handshakeLimits() throws {
    let torrent = Digest20(sha1: Data("t34".utf8))
    func randomness(_ padding: Int = 0, _ inner: Int = 0) -> EncryptionHandshake.Randomness {
        .init(exponent: (0..<20).map { _ in .random(in: .min ... .max) }, padding: Data(count: padding), innerPadding: Data(count: inner))
    }
    func initiator(_ padding: Int = 0, _ inner: Int = 0, plaintext: Bool = true) -> EncryptionHandshake {
        EncryptionHandshake(connectingTo: torrent, greeting: Data(count: 68), allowsPlaintext: plaintext, randomness: randomness(padding, inner))
    }
    func receiver(_ padding: Int = 0, _ inner: Int = 0, plaintext: Bool = true, knows: Bool = true) -> EncryptionHandshake {
        EncryptionHandshake(acceptingFor: { knows ? [torrent] : [] }, allowsPlaintext: plaintext, randomness: randomness(padding, inner))
    }
    /// nil: both agreed.
    func meet(_ a: EncryptionHandshake, _ b: EncryptionHandshake) -> EncryptionHandshake.Failure.Reason? {
        var (a, b) = (a, b)
        do throws(EncryptionHandshake.Failure) {
            let key = try b.receive(a.opening())
            let choice = try b.receive(try a.receive(key))
            _ = try a.receive(choice)
            return a.result?.method == b.result?.method && a.result != nil ? nil : .unavailable
        } catch { return error.reason }
    }
    #expect(meet(initiator(512, 512), receiver(512, 512)) == nil)
    #expect(meet(initiator(plaintext: false), receiver(plaintext: false)) == nil)
    // One byte too many, in each of the four places.
    #expect(meet(initiator(513), receiver()) == .notSynchronised)
    #expect(meet(initiator(), receiver(513)) == .notSynchronised)
    #expect(meet(initiator(0, 513), receiver()) == .oversizedPadding)
    #expect(meet(initiator(), receiver(0, 513)) == .oversizedPadding)
    #expect(meet(initiator(), receiver(knows: false)) == .unknownTorrent)

    // Keys that make the secret guessable.
    var largest = EncryptionHandshake.field.modulus.bigEndian
    #expect(throws: EncryptionHandshake.Failure(reason: .badKey)) { var side = receiver(); _ = try side.receive(Data(largest)) }
    largest[95] -= 1
    for key in [Data(count: 96), Data(UInt768(1).bigEndian), Data(largest), Data(repeating: 0xFF, count: 96)] {
        #expect(throws: EncryptionHandshake.Failure(reason: .badKey)) { var side = receiver(); _ = try side.receive(key) }
        #expect(throws: EncryptionHandshake.Failure(reason: .badKey)) { var side = initiator(); _ = try side.receive(key) }
    }
    // The receiver gives up at 628 bytes, the initiator at 616, however slowly they come.
    for (side, limit) in [(receiver(), 628), (initiator(), 616)] {
        var side = side
        var count = 0
        #expect(throws: EncryptionHandshake.Failure(reason: .notSynchronised)) {
            while count < 10_000 {
                count += 1
                _ = try side.receive(Data([0x47]))
            }
        }
        #expect(count == limit)
    }
    // A plain greeting is known at once for what it is.
    #expect(throws: EncryptionHandshake.Failure(reason: .notSynchronised)) { var side = initiator(); _ = try side.receive(Data([19]) + protocolName) }
}

// Long computations: on the simulation queue, so that tests that wait for the network get the processor.
@Test @Simulation func T34_handshakeFuzz() async throws {
    var random = SeededGenerator(state: 34)
    let torrent = Digest20(sha1: Data("fuzz".utf8))
    func randomness() -> EncryptionHandshake.Randomness {
        .init(exponent: (0..<20).map { _ in .random(in: .min ... .max, using: &random) }, padding: Data(count: .random(in: 0...512, using: &random)),
              innerPadding: Data(count: .random(in: 0...512, using: &random)))
    }
    func damaged(_ data: Data) -> Data {
        var data = data
        guard !data.isEmpty else { return data }
        switch Int.random(in: 0..<4, using: &random) {
        case 0: data[Int.random(in: 0..<data.count, using: &random)] ^= 1 << UInt8.random(in: 0..<8, using: &random)
        case 1: data = Data(data.prefix(.random(in: 0..<data.count, using: &random)))
        case 2: data.insert(.random(in: .min ... .max, using: &random), at: Int.random(in: 0..<data.count, using: &random))
        default: data.append(contentsOf: (0..<1_000).map { _ in .random(in: .min ... .max, using: &random) })
        }
        return data
    }
    var (agreed, refused) = (0, 0)
    for _ in 0..<150 {
        // Slow in a debug build: other tests get their turn.
        await Task.yield()
        var a = EncryptionHandshake(connectingTo: torrent, greeting: Data(count: 68), allowsPlaintext: true, randomness: randomness())
        var b = EncryptionHandshake(acceptingFor: { [torrent] }, allowsPlaintext: true, randomness: randomness())
        let place = Int.random(in: 0..<4, using: &random)
        do {
            let first = place == 0 ? damaged(a.opening()) : a.opening()
            var reply = try feed(&b, first, &random)
            if place == 1 { reply = damaged(reply) }
            var second = try feed(&a, reply, &random)
            if place == 2 { second = damaged(second) }
            var third = try feed(&b, second, &random)
            if place == 3 { third = damaged(third) }
            _ = try feed(&a, third, &random)
            agreed += 1
        } catch { refused += 1 }
    }
    // Damage to padding does no harm; everything else is noticed or leaves a side waiting.
    #expect(agreed > 0 && refused > 0)
}

// MARK: - Transfers

/// The limits of the listener are 10 connections a second, so these run one after another.
@Suite(.serialized) struct EncryptedTransferTests {
    private func seeder(_ fixture: TorrentFixture, _ mode: TorrentEncryption) async throws -> (TestClient, Job, UInt16) {
        let seeder = try TestClient { $0.torrentEncryption = mode } environment: { $0.tracker = FakeTracker.peers { [] } }
        let (job, _) = try await seeder.seed(fixture)
        return (seeder, job, try #require(seeder.client.portStatus.listening))
    }

    private func leecher(_ mode: TorrentEncryption, _ port: UInt16) throws -> TestClient {
        try TestClient { $0.torrentEncryption = mode } environment: { $0.tracker = FakeTracker.peers { [port] } }
    }

    private func download(_ fixture: TorrentFixture, _ mode: TorrentEncryption, from port: UInt16) async throws {
        let leecher = try leecher(mode, port)
        let log = EventLog(leecher.client.start(try await leecher.job(fixture), resume: false))
        let finished = try #require(await log.finish())
        #expect(fixture.matches(URL(filePath: finished.partPath)))
        await leecher.client.shutDown()
    }

    @Test func T30_requireMeetsRequire() async throws {
        let fixture = TorrentFixture.single("t30.bin", size: 8 * mebibyte + 77, trackers: elsewhere)
        let (seeder, job, port) = try await seeder(fixture, .require)
        let tap = try await WireTap.start(to: port)
        let leecher = try leecher(.require, tap.port)
        let log = EventLog(leecher.client.start(try await leecher.job(fixture), resume: false))
        await eventually { await seeder.client.torrentSnapshot(job.id)?.peers.first?.isEncrypted == true }
        let finished = try #require(await log.finish())
        #expect(fixture.matches(URL(filePath: finished.partPath)))
        await leecher.client.shutDown()
        await seeder.client.shutDown()

        #expect(tap.connections.count == 1)
        let seen = try #require(tap.connections.first)
        #expect(seen.down.count > Int(fixture.totalLength))
        for data in [seen.up, seen.down] {
            #expect(data.firstRange(of: protocolName) == nil && data.firstRange(of: fixture.infoHash) == nil)
        }
        #expect(seen.down.firstRange(of: fixture.data(offset: 0, length: 64)) == nil)
    }

    @Test func T31_requireAndOffDoNotMeet() async throws {
        let fixture = TorrentFixture.single("t31.bin", size: 100_000, trackers: elsewhere)
        for (mine, theirs) in [(TorrentEncryption.require, TorrentEncryption.off), (.off, .require)] {
            let (seeder, seedJob, port) = try await seeder(fixture, theirs)
            let tap = try await WireTap.start(to: port)
            let leecher = try leecher(mine, tap.port)
            let job = try await leecher.job(fixture)
            let log = EventLog(leecher.client.start(job, resume: false))
            await eventually { !tap.connections.isEmpty }
            await eventually { leecher.client.connectionCount == 0 && seeder.client.connectionCount == 0 }
            #expect(await leecher.client.torrentSnapshot(job.id)?.phase == .downloading)
            #expect(await seeder.client.torrentSnapshot(seedJob.id)?.peersConnected == 0)
            // One attempt, no second one without encryption.
            #expect(tap.connections.count == 1)
            #expect((tap.connections.first?.up.firstRange(of: protocolName) != nil) == (mine == .off))
            #expect(log.failure == nil && log.progress.allSatisfy { $0.received == 0 })
            await leecher.client.shutDown()
            await seeder.client.shutDown()
        }
    }

    @Test func T32_preferFallsBackToPlaintext() async throws {
        let fixture = TorrentFixture.single("t32.bin", size: 2 * mebibyte, trackers: elsewhere)
        let (seeder, _, port) = try await seeder(fixture, .off)
        let tap = try await WireTap.start(to: port)
        try await download(fixture, .prefer, from: tap.port)
        #expect(tap.connections.count == 2)
        // The tap would have seen the string in T30, had it been there.
        #expect(tap.connections.map { $0.up.starts(with: Data([19]) + protocolName) } == [false, true])
        await seeder.client.shutDown()
    }

    @Test func T32_preferTakesPlainCallersAndEncryptsWithItsLike() async throws {
        let fixture = TorrentFixture.single("t32b.bin", size: mebibyte, trackers: elsewhere)
        let (seeder, _, port) = try await seeder(fixture, .prefer)
        for mode in [TorrentEncryption.off, .prefer, .require] {
            let tap = try await WireTap.start(to: port)
            try await download(fixture, mode, from: tap.port)
            #expect(tap.connections.count == 1)
            #expect((tap.connections.first?.up.firstRange(of: protocolName) != nil) == (mode == .off))
        }
        await seeder.client.shutDown()
    }

    /// A peer that takes the encrypted bytes and says nothing is left after 10 seconds, and met
    /// again in plain.
    @Test func T32_aSilentPeerIsTriedInPlaintextAfterTheTimeLimit() async throws {
        let clock = ManualClock()
        let time = TimeSource.make(clock)
        let made = Mutex<[SilentStream]>([])
        struct Connector: StreamConnecting {
            let make: @Sendable () -> SilentStream
            func stream(to address: PeerAddress) -> (any ByteStream)? { make() }
        }
        for (mode, attempts) in [(TorrentEncryption.prefer, 2), (.require, 1)] {
            made.withLock { $0 = [] }
            let dialer = PeerDialer(connector: Connector {
                let stream = SilentStream()
                made.withLock { $0.append(stream) }
                return stream
            }, time: time, encryption: { mode })
            let stream = try #require(dialer.stream(to: SilentStream.address, torrent: Digest20(sha1: Data()), greeting: Data("hello".utf8)))
            let outcome = Mutex<Bool?>(nil)
            stream.open { error in outcome.withLock { $0 = error == nil } }
            await eventually { made.withLock { $0.first?.written.count ?? 0 } >= 96 && clock.sleeperCount > 0 }
            await clock.advance(by: .milliseconds(9_900))
            #expect(outcome.withLock { $0 } == nil && made.withLock { $0.count } == 1)
            await clock.advance(by: .milliseconds(200))
            await eventually { outcome.withLock { $0 } != nil }
            #expect(outcome.withLock { $0 } == (mode == .prefer))
            let streams = made.withLock { $0 }
            #expect(streams.count == attempts && streams[0].isClosed)
            if mode == .prefer { #expect(streams[1].written == Data("hello".utf8) && !streams[1].isClosed) }
            stream.close()
            #expect(!streams.contains { !$0.isClosed })
        }
        // Closing in the middle ends it, although the stream below never calls back.
        let dialer = PeerDialer(connector: Connector { SilentStream() }, time: time, encryption: { .prefer })
        let stream = try #require(dialer.stream(to: SilentStream.address, torrent: Digest20(sha1: Data()), greeting: Data()))
        let isOver = Atomic(false)
        stream.open { _ in isOver.store(true, ordering: .relaxed) }
        stream.close()
        await eventually { isOver.load(ordering: .relaxed) }
    }

    // MARK: Against the reference

    /// The Python side opens the connection to a Swift client that insists on encryption.
    @Test(arguments: [2, 3], [nil, 0, 512] as [Int?]) func referenceConnectsToSwift(methods: Int, padding: Int?) async throws {
        let fixture = TorrentFixture.single("in.bin", size: mebibyte, trackers: elsewhere)
        let (seeder, _, port) = try await seeder(fixture, .require)
        let bridge = try await EncryptionReference.bridge("wrap", to: port, torrent: fixture.infoHash,
                                                          ["--methods", String(methods)] + (padding.map { ["--pad", String($0)] } ?? []))
        try await download(fixture, .off, from: bridge.port)
        await eventually { !bridge.handshakes.isEmpty }
        let handshake = try #require(bridge.handshakes.first)
        #expect(handshake.ok && handshake.select == 2 && bridge.handshakes.count == 1)
        await seeder.client.shutDown()
    }

    /// A Swift client that insists on encryption opens the connection to the Python side.
    @Test(arguments: [nil, 0, 512] as [Int?]) func swiftConnectsToReference(padding: Int?) async throws {
        let fixture = TorrentFixture.single("out.bin", size: mebibyte, trackers: elsewhere)
        let (seeder, _, port) = try await seeder(fixture, .off)
        let bridge = try await EncryptionReference.bridge("unwrap", to: port, torrent: fixture.infoHash, padding.map { ["--pad", String($0)] } ?? [])
        try await download(fixture, .require, from: bridge.port)
        await eventually { !bridge.handshakes.isEmpty }
        let handshake = try #require(bridge.handshakes.first)
        #expect(handshake.ok && handshake.provide == 2 && handshake.select == 2 && bridge.handshakes.count == 1)
        // The handshake of the peer protocol travels as the initial payload.
        let payload = Data(bytes(handshake.payload ?? ""))
        #expect(PeerHandshake(payload)?.infoHash.bytes == fixture.infoHash)
        await seeder.client.shutDown()
    }

    /// `crypto_select` 1: the handshake is encrypted, the rest is not.
    @Test func plaintextAfterTheHandshakeWithTheReference() async throws {
        let fixture = TorrentFixture.single("plain.bin", size: mebibyte, trackers: elsewhere)
        let (plain, _, plainPort) = try await seeder(fixture, .off)
        let acceptor = try await EncryptionReference.bridge("unwrap", to: plainPort, torrent: fixture.infoHash, ["--methods", "1"])
        try await download(fixture, .prefer, from: acceptor.port)
        await eventually { !acceptor.handshakes.isEmpty }
        #expect(acceptor.handshakes.map(\.select) == [1] && acceptor.handshakes.first?.provide == 3)
        await plain.client.shutDown()

        let (prefers, _, port) = try await seeder(fixture, .prefer)
        let caller = try await EncryptionReference.bridge("wrap", to: port, torrent: fixture.infoHash, ["--methods", "1"])
        try await download(fixture, .off, from: caller.port)
        await eventually { !caller.handshakes.isEmpty }
        #expect(caller.handshakes.map(\.select) == [1])
        await prefers.client.shutDown()

        // Refused by a client that insists.
        let (insists, _, strictPort) = try await seeder(fixture, .require)
        let refused = try await EncryptionReference.bridge("wrap", to: strictPort, torrent: fixture.infoHash, ["--methods", "1"])
        let peer = ScriptedPeer.connect(toPort: refused.port)
        try await peer.send(ScriptedPeer.handshake(infoHash: fixture.infoHash, peerID: "-XX0001-hostilehosti"))
        #expect(await peer.waitForClose(within: .seconds(10)))
        await eventually { !refused.handshakes.isEmpty }
        #expect(refused.handshakes.map(\.ok) == [false] && insists.client.connectionCount == 0)
        await insists.client.shutDown()
    }

    // MARK: Hostile callers

    @Test func T34_hostileCallersAreClosed() async throws {
        let fixture = TorrentFixture.single("t34.bin", size: 100_000, trackers: elsewhere)
        let clock = ManualClock()
        let client = try TestClient(clock: clock) { _ in } environment: { $0.tracker = FakeTracker.peers { [] } }
        _ = try await client.seed(fixture)
        let port = try #require(client.client.portStatus.listening)
        let torrent = try #require(Digest20(fixture.infoHash))
        var key = Data(repeating: 0x47, count: 96)
        key[0] = 1

        for (name, bytes) in [("garbage", Data(repeating: 0x47, count: 700)), ("endless padding", key + Data(count: 1 << 16)), ("zero key", Data(count: 96)),
                              ("plain handshake for another torrent", ScriptedPeer.handshake(infoHash: Data(count: 20), peerID: "-XX0001-hostilehosti"))] {
            let peer = ScriptedPeer.connect(toPort: port)
            try? await peer.send(bytes)
            #expect(await peer.waitForClose(within: .seconds(10)), "\(name)")
            await clock.advance(by: .milliseconds(300))
        }

        // The encrypted handshake names one torrent, the peer handshake inside it another.
        let peer = ScriptedPeer.connect(toPort: port)
        var side = EncryptionHandshake(connectingTo: torrent, greeting: ScriptedPeer.handshake(infoHash: Data(count: 20), peerID: "-XX0001-hostilehosti"),
                                       allowsPlaintext: true, randomness: try #require(.init()))
        try await peer.send(side.opening())
        try await peer.send(try side.receive(try await peer.receive(exactly: 96)))
        #expect(await peer.waitForClose(within: .seconds(10)))

        // Too slow: one that says nothing after the key, and one that stops before the payload is whole.
        await clock.advance(by: .seconds(1))
        let silent = ScriptedPeer.connect(toPort: port)
        try await silent.send(key)
        _ = try await silent.receive(exactly: 96)
        let partial = ScriptedPeer.connect(toPort: port)
        var half = EncryptionHandshake(connectingTo: torrent, greeting: Data([19]) + protocolName, allowsPlaintext: true, randomness: try #require(.init()))
        try await partial.send(half.opening())
        try await partial.send(try half.receive(try await partial.receive(exactly: 96)))
        async let isSilentClosed = silent.waitForClose(within: .seconds(10))
        async let isPartialClosed = partial.waitForClose(within: .seconds(10))
        await clock.advance(by: .seconds(11))
        #expect(await isSilentClosed)
        #expect(await isPartialClosed)
        #expect(client.client.connectionCount == 0)
        await client.client.shutDown()
    }

    @Test func incomingFollowsTheSetting() async throws {
        let fixture = TorrentFixture.single("modes.bin", size: 100_000, trackers: elsewhere)
        let client = try TestClient { $0.torrentEncryption = .require } environment: { $0.tracker = FakeTracker.peers { [] } }
        _ = try await client.seed(fixture)
        let port = try #require(client.client.portStatus.listening)
        let greeting = ScriptedPeer.handshake(infoHash: fixture.infoHash, peerID: "-XX0001-hostilehosti")
        let plain = ScriptedPeer.connect(toPort: port)
        try await plain.send(greeting)
        #expect(await plain.waitForClose(within: .seconds(10)))

        // The setting counts from the next connection on.
        await client.changeSettings { $0.torrentEncryption = .off }
        let again = ScriptedPeer.connect(toPort: port)
        try await again.send(greeting)
        #expect(try await again.receive(exactly: 68).starts(with: Data([19]) + protocolName))
        let encrypted = ScriptedPeer.connect(toPort: port)
        try await encrypted.send(Data(repeating: 0x47, count: 96))
        #expect(await encrypted.waitForClose(within: .seconds(10)))
        await client.client.shutDown()
    }
}

/// Opens, takes everything, and never says a word, not even when closed.
private final class SilentStream: ByteStream {
    static let address = PeerAddress(host: "127.0.0.1", port: 9)!
    private let state = Mutex((written: Data(), isClosed: false))
    var written: Data { state.withLock { $0.written } }
    var isClosed: Bool { state.withLock { $0.isClosed } }

    let remote = SilentStream.address
    let transport = TorrentProgress.PeerRow.Transport.utp
    func open(_ completion: @escaping @Sendable ((any Error)?) -> Void) { completion(nil) }
    func read(minimum: Int, maximum: Int, _ completion: @escaping @Sendable (Data, Bool) -> Void) {}
    func write(_ data: Data, _ completion: @escaping @Sendable (Bool) -> Void) {
        state.withLock { $0.written += data }
        completion(true)
    }
    func finishWriting() {}
    func close() { state.withLock { $0.isClosed = true } }
}
