import CryptoKit
import Foundation
import MacDMModels
import MacDMTestSupport
import Synchronization
import Testing
@testable import MacDMTorrent

// uTP over real loopback sockets: against the Python reference, between clients, and through a bad network.

private let elsewhere = [["http://127.0.0.1:9/a"]]
private func hex(_ data: some Sequence<UInt8>) -> String { data.map { String(format: "%02x", $0) }.joined() }

/// TCP does not exist.
private struct NoTCP: StreamConnecting {
    func stream(to address: PeerAddress) -> (any ByteStream)? { nil }
}

/// A uTP service with a port of its own, without a torrent client.
private final class Endpoint: Sendable {
    let udp: UDPPort
    let service: UTPService
    let port: UInt16
    let streams: AsyncStream<UTPStream>

    init(clock: any Clock<Duration> = ContinuousClock(), accepts: Bool = true) async throws {
        let policy = NetworkPolicy.loopback { LoopbackGuard.allows(host: $0) }
        udp = UDPPort(policy: policy)
        let (streams, continuation) = AsyncStream<UTPStream>.makeStream()
        self.streams = streams
        service = UTPService(udp: udp, policy: policy, time: .make(clock)) { continuation.yield($0) }
        await service.apply(isEnabled: true, accepts: accepts, port: 0)
        port = await udp.port ?? 0
    }

    func stream(to port: UInt16) throws -> any ByteStream {
        let address = try #require(PeerAddress(host: "127.0.0.1", port: port))
        return try #require(service.stream(to: address))
    }

    func next() async throws -> UTPStream {
        for await stream in streams { return stream }
        throw CancellationError()
    }
}

extension ByteStream {
    fileprivate func take(_ minimum: Int = 1, _ maximum: Int = 65_536) async -> (Data, Bool) {
        await withCheckedContinuation { continuation in read(minimum: minimum, maximum: maximum) { continuation.resume(returning: ($0, $1)) } }
    }

    @discardableResult
    fileprivate func put(_ data: Data) async -> Bool { await withCheckedContinuation { continuation in write(data) { continuation.resume(returning: $0) } } }

    fileprivate func takeAll() async -> Data {
        var result = Data()
        while true {
            let (data, isAtEnd) = await take()
            result += data
            if isAtEnd { return result }
        }
    }
}

// MARK: - The reference

@Test func T27_packetsMatchTheReference() async throws {
    struct Fields: Codable { var type, id, timestamp, difference, window, seq, ack: Int; var sack, payload: String }
    var random = SeededGenerator(state: 29)
    func noise(_ count: Int) -> Data { Data((0..<count).map { _ in UInt8.random(in: .min ... .max, using: &random) }) }
    let packets: [UTPPacket] = (0..<200).map { index in
        var packet = UTPPacket(kind: UTPPacket.Kind(rawValue: UInt8(index % 5))!, connectionID: .random(in: .min ... .max, using: &random),
                               sequence: .random(in: .min ... .max, using: &random))
        packet.timestamp = .random(in: .min ... .max, using: &random)
        packet.timestampDifference = .random(in: .min ... .max, using: &random)
        packet.window = .random(in: .min ... .max, using: &random)
        packet.acknowledgement = .random(in: .min ... .max, using: &random)
        if index % 3 == 0 { packet.selectiveAck = noise(4 * (index % 63 + 1)) }
        if index % 5 == 0 { packet.payload = noise(index + 1) }
        return packet
    }
    let lines = try packets.map { packet in
        let fields = Fields(type: Int(packet.kind.rawValue), id: Int(packet.connectionID), timestamp: Int(packet.timestamp),
                            difference: Int(packet.timestampDifference), window: Int(packet.window), seq: Int(packet.sequence),
                            ack: Int(packet.acknowledgement), sack: hex(packet.selectiveAck ?? Data()), payload: hex(packet.payload))
        return String(decoding: try JSONEncoder().encode(fields), as: UTF8.self)
    }
    #expect(try await UTPReference.run("packets", lines) == packets.map { hex($0.encoded) })

    // Damaged packets: both take the same ones.
    let damaged: [Data] = packets.map { packet in
        var data = packet.encoded
        data[Int.random(in: 0..<min(24, data.count), using: &random)] = UInt8.random(in: 0...5, using: &random)
        return Data(data.prefix(.random(in: 15...max(16, data.count), using: &random)))
    }
    let answers = try await UTPReference.run("parse", damaged.map { hex($0) })
    #expect(answers.count == damaged.count)
    for (data, answer) in zip(damaged, answers) {
        // The script reports data without data later, and takes the second of two bit fields.
        guard let fields = try? JSONDecoder().decode(Fields.self, from: Data(answer.utf8)) else {
            #expect(UTPPacket(data) == nil, "\(hex(data))")
            continue
        }
        guard let packet = UTPPacket(data) else {
            #expect(fields.type == 0 && fields.payload.isEmpty || data[data.startIndex + 1] == 1, "\(hex(data))")
            continue
        }
        #expect(Int(packet.sequence) == fields.seq && hex(packet.payload) == fields.payload && hex(packet.selectiveAck ?? Data()) == fields.sack)
    }
}

@Test(arguments: [[], ["--sequence", "65520"], ["--ignore", "3,20,21", "--withhold", "4,30"]])
func T27_callingTheReference(_ options: [String]) async throws {
    let reference = try UTPReference("listen", options)
    let endpoint = try await Endpoint()
    let stream = try endpoint.stream(to: try await reference.port())
    #expect(await stream.openNow() == nil)
    let sent = RangeContent(seed: 5, size: 400_000).data(0..<400_000)
    async let echo = stream.takeAll()
    for start in stride(from: 0, to: sent.count, by: 50_000) { #expect(await stream.put(Data(sent[start..<(start + 50_000)]))) }
    stream.finishWriting()
    #expect(await echo == sent)
    let facts = try await reference.facts()
    #expect(facts.violations == [] && facts.received == sent.count && facts.ended && !facts.reset)
    #expect(facts.largestPacket == 1_400)
    // Gaps on both sides were reported and understood.
    if options.first == "--ignore" { #expect(facts.selectiveAcksSent > 0 && facts.selectiveAcksSeen > 0) }
    await eventually { await endpoint.service.connectionCount == 0 }
    stream.close()
    await endpoint.service.shutDown()
}

@Test(arguments: [[], ["--sequence", "65535"], ["--ignore", "3,20,21", "--withhold", "4,30"]])
func T27_calledByTheReference(_ options: [String]) async throws {
    let endpoint = try await Endpoint()
    let reference = try UTPReference("connect", ["--port", String(endpoint.port), "--size", "300000"] + options)
    let stream = try await endpoint.next()
    #expect(await stream.openNow() == nil)
    var count = 0
    while true {
        let (data, isAtEnd) = await stream.take()
        count += data.count
        if !data.isEmpty { #expect(await stream.put(data)) }
        if isAtEnd { break }
    }
    stream.close()
    let facts = try await reference.facts()
    #expect(count == 300_000 && facts.matches && facts.violations == [] && facts.ended && !facts.reset)
    if options.first == "--ignore" { #expect(facts.selectiveAcksSent > 0 && facts.selectiveAcksSeen > 0) }
    await eventually { await endpoint.service.connectionCount == 0 }
    await endpoint.service.shutDown()
}

@Test func T27_resetsInBothDirections() async throws {
    let endpoint = try await Endpoint()
    let breaker = try UTPReference("connect", ["--port", String(endpoint.port), "--size", "100000", "--reset-after", "1"])
    let stream = try await endpoint.next()
    #expect(await stream.openNow() == nil)
    // The reset may come before all of this has been sent.
    await stream.put(await stream.take().0)
    // The reset ends reading.
    _ = await stream.takeAll()
    #expect(try await breaker.facts().reset)
    stream.close()

    let victim = try UTPReference("listen")
    let caller = try endpoint.stream(to: try await victim.port())
    #expect(await caller.openNow() == nil)
    caller.write(Data(count: 2_000_000)) { _ in }
    _ = await caller.take()
    caller.close()
    let facts = try await victim.facts()
    #expect(facts.reset && facts.violations == [])
    await eventually { await endpoint.service.connectionCount == 0 }
    await endpoint.service.shutDown()
}

extension UTPService {
    fileprivate var sizes: [Int] { connections.map(\.bufferedBytes) }
}

// MARK: - Hostile input

/// A plain UDP socket.
final class RawSocket: Sendable {
    let descriptor = socket(AF_INET, SOCK_DGRAM, 0)
    let port: UInt16
    private let collected = Mutex<[Data]>([])
    /// Everything that has arrived so far.
    var packets: [Data] {
        let new = receiveAll()
        return collected.withLock { collected in
            collected += new
            return collected
        }
    }

    init() {
        let descriptor = descriptor
        var address = Self.address(0)
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                _ = bind(descriptor, $0, length)
                _ = getsockname(descriptor, $0, &length)
            }
        }
        port = UInt16(bigEndian: address.sin_port)
        _ = fcntl(descriptor, F_SETFL, O_NONBLOCK)
    }
    deinit { close(descriptor) }

    private static func address(_ port: UInt16) -> sockaddr_in {
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = port.bigEndian
        address.sin_addr.s_addr = UInt32(0x7F00_0001).bigEndian
        return address
    }

    func send(_ data: Data, to port: UInt16) {
        var target = Self.address(port)
        withUnsafePointer(to: &target) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { _ = sendto(descriptor, [UInt8](data), data.count, 0, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
    }

    func receiveAll() -> [Data] {
        var result: [Data] = []
        var buffer = [UInt8](repeating: 0, count: 2_048)
        while true {
            let count = recv(descriptor, &buffer, buffer.count, 0)
            guard count >= 0 else { return result }
            result.append(Data(buffer.prefix(count)))
        }
    }
}

@Test func T29_packetFuzz() async throws {
    let clock = ManualClock()
    let endpoint = try await Endpoint(clock: clock)
    let known = try #require(PeerAddress(host: "127.0.0.1", port: 40_000))
    let stranger = try #require(PeerAddress(host: "127.0.0.1", port: 40_001))
    let service = endpoint.service
    func feed(_ data: Data, _ address: PeerAddress) async {
        await onQueue(service) { if service.accepts(data) { service.receive(data, from: address) } }
    }
    // One real connection, which has to survive.
    await feed(UTPPacket(kind: .syn, connectionID: 700, window: 100_000, sequence: 1).encoded, known)
    #expect(await service.connectionCount == 1)

    var random = SeededGenerator(state: 29)
    var made = 0
    for index in 0..<20_000 {
        if index % 500 == 0 { await Task.yield() }
        var packet = UTPPacket(kind: UTPPacket.Kind(rawValue: .random(in: 0...3, using: &random))!,
                               connectionID: Bool.random(using: &random) ? .random(in: 698...703, using: &random) : .random(in: .min ... .max, using: &random),
                               timestamp: .random(in: .min ... .max, using: &random), timestampDifference: .random(in: .min ... .max, using: &random),
                               window: .random(in: .min ... .max, using: &random), sequence: .random(in: 0...4_000, using: &random),
                               acknowledgement: .random(in: .min ... .max, using: &random))
        if packet.kind == .reset, packet.connectionID.distance(after: 700).magnitude <= 1 { packet.kind = .fin }
        if Bool.random(using: &random) { packet.selectiveAck = Data((0..<4 * Int.random(in: 1...63, using: &random)).map { _ in .random(in: .min ... .max, using: &random) }) }
        packet.payload = Data((0..<Int.random(in: 0...60, using: &random)).map { _ in .random(in: .min ... .max, using: &random) })
        var data = packet.encoded
        for _ in 0..<Int.random(in: 0...3, using: &random) {
            // The first byte stays what it is in half of them, or none would get far.
            data[Int.random(in: (Bool.random(using: &random) ? 1 : 0)..<data.count, using: &random)] = .random(in: .min ... .max, using: &random)
        }
        if index % 7 == 0 { data = Data(data.prefix(.random(in: 0...data.count, using: &random))) }
        // Damage must not make a SYN: those are for the next test. Nor a reset that is right.
        if let parsed = UTPPacket(data) {
            made += 1
            if parsed.kind == .syn || parsed.kind == .reset { continue }
        }
        await feed(data, Bool.random(using: &random) ? known : stranger)
    }
    #expect(made > 5_000)
    let connections = await onQueue(service) { service.assumeIsolated { $0.connections.map { ($0.receiveID, $0.bufferedBytes, $0.outOfOrderCount) } } }
    #expect(connections.map(\.0) == [701])
    #expect(connections.allSatisfy { $0.1 <= UTPConnection.maximumReceiveBuffer + 2_048 && $0.2 <= 2_000 })
    await service.shutDown()
}

/// Runs `body` on the queue packets are handed over on.
private func onQueue<T: Sendable>(_ service: UTPService, _ body: @escaping @Sendable () -> T) async -> T {
    await withCheckedContinuation { continuation in service.queue.async { continuation.resume(returning: body()) } }
}

@Test func T29_resetsNeedAMatchingID() async throws {
    let endpoint = try await Endpoint(clock: ManualClock())
    let service = endpoint.service
    let address = try #require(PeerAddress(host: "127.0.0.1", port: 40_000))
    let other = try #require(PeerAddress(host: "127.0.0.1", port: 40_001))
    func feed(_ packet: UTPPacket, _ address: PeerAddress) async { await onQueue(service) { service.receive(packet.encoded, from: address) } }
    let syn = UTPPacket(kind: .syn, connectionID: 700, window: 100_000, sequence: 1)
    await feed(syn, address)
    for id in [698, 699, 702, 703, 0] as [UInt16] { await feed(UTPPacket(kind: .reset, connectionID: id, sequence: 1), address) }
    await feed(UTPPacket(kind: .reset, connectionID: 701, sequence: 1), other)
    #expect(await service.connectionCount == 1)
    await feed(UTPPacket(kind: .reset, connectionID: 701, sequence: 1), address)
    #expect(await service.connectionCount == 0)
    // From a host that has forgotten the connection it carries the id we send with.
    await feed(syn, address)
    #expect(await service.connectionCount == 1)
    await feed(UTPPacket(kind: .reset, connectionID: 700, sequence: 1), address)
    #expect(await service.connectionCount == 0)
    await service.shutDown()
}

@Test func T29_aFloodOfSYNsIsBounded() async throws {
    let clock = ManualClock()
    let endpoint = try await Endpoint(clock: clock)
    let service = endpoint.service
    let raw = RawSocket()
    func flood(_ first: UInt16) async {
        for index in 0..<200 as Range<UInt16> {
            let data = UTPPacket(kind: .syn, connectionID: first &+ index * 4, window: 1, sequence: 1).encoded
            let address = PeerAddress(host: "127.0.0.1", port: raw.port)!
            await onQueue(service) { service.receive(data, from: address) }
        }
    }
    await flood(0)
    #expect(await service.connectionCount == UTPService.maximumAcceptedPerSecond)
    for second in 1..<20 {
        await clock.advance(by: .seconds(1))
        await flood(UInt16(second * 1_000))
    }
    // None has sent data, so no more than this many are kept.
    #expect(await service.connectionCount <= UTPService.maximumUnproven)
    #expect(await service.sizes.allSatisfy { $0 == 0 })

    // Packets without a connection are answered with a reset of the same size at most, now and then.
    _ = raw.receiveAll()
    await clock.advance(by: .seconds(2))
    let stray = UTPPacket(kind: .data, connectionID: 65_000, sequence: 7, payload: Data([1])).encoded
    for _ in 0..<500 { raw.send(stray, to: endpoint.port) }
    var resets: [UTPPacket] = []
    await eventually {
        resets += raw.receiveAll().compactMap(UTPPacket.init).filter { $0.kind == .reset }
        return !resets.isEmpty
    }
    await onQueue(service) {}
    resets += raw.receiveAll().compactMap(UTPPacket.init).filter { $0.kind == .reset }
    #expect(resets.count <= UTPService.maximumResetsPerSecond && resets.allSatisfy { $0.connectionID == 65_000 && $0.acknowledgement == 7 })
    // Switched off, nobody gets in.
    await service.shutDown()
    #expect(await service.connectionCount == 0)
}

@Test func T29_nothingIsAcceptedWhenIncomingIsOff() async throws {
    let endpoint = try await Endpoint(clock: ManualClock(), accepts: false)
    let address = try #require(PeerAddress(host: "127.0.0.1", port: 40_000))
    let service = endpoint.service
    await onQueue(service) { service.receive(UTPPacket(kind: .syn, connectionID: 1, sequence: 1).encoded, from: address) }
    #expect(await service.connectionCount == 0)
    await service.shutDown()
}

// MARK: - Whole clients

/// The limits of the listener are 10 connections a second, and these move much data.
@Suite(.serialized) struct UTPTransferTests {
    private func client(_ peers: @escaping @Sendable () -> [UInt16] = { [] }, encryption: TorrentEncryption = .prefer, tcp: Bool = false,
                        _ change: (inout Settings) -> Void = { _ in }) throws -> TestClient {
        try TestClient {
            $0.torrentUTPEnabled = true
            $0.torrentEncryption = encryption
            change(&$0)
        } environment: {
            $0.tracker = FakeTracker.peers(peers)
            if !tcp { $0.connector = NoTCP() }
        }
    }

    private func transport(_ client: TestClient, _ id: Job.ID) async -> [TorrentProgress.PeerRow] { await client.client.torrentSnapshot(id)?.peers ?? [] }

    @Test func T25_transferWithoutTCP() async throws {
        let fixture = TorrentFixture.single("t25.bin", size: 64 * mebibyte, trackers: elsewhere)
        let seeder = try client()
        let (job, _) = try await seeder.seed(fixture)
        let port = try #require(seeder.client.portStatus.listening)
        let udpPort = await seeder.client.udp.port
        #expect(udpPort == port)
        let leecher = try client({ [port] })
        let start = ContinuousClock.now
        let log = EventLog(leecher.client.start(try await leecher.job(fixture), resume: false))
        await eventually { await self.transport(seeder, job.id).first?.transport == .utp }
        let finished = try #require(await log.finish(within: .seconds(300)))
        print("uTP: 64 MiB in \((ContinuousClock.now - start).seconds) s")
        #expect(fixture.matches(URL(filePath: finished.partPath)))
        await leecher.client.shutDown()
        await seeder.client.shutDown()
        let (left, open) = (await seeder.client.utp.connectionCount, await seeder.client.udp.port)
        #expect(left == 0 && open == nil)
    }

    /// Run by hand: MACDM_TORRENT_BENCH=<MiB> swift test -c release --filter utpThroughput
    @Test(.enabled(if: ProcessInfo.processInfo.environment["MACDM_TORRENT_BENCH"] != nil))
    func utpThroughput() async throws {
        let size = Int64(ProcessInfo.processInfo.environment["MACDM_TORRENT_BENCH"] ?? "") ?? 256
        let fixture = TorrentFixture.single("bench.bin", size: size * mebibyte, pieceLength: 1 << 20, trackers: elsewhere)
        let seeder = try client(encryption: .off)
        try await seeder.seed(fixture)
        let port = try #require(seeder.client.portStatus.listening)
        let leecher = try client({ [port] }, encryption: .off)
        let job = try await leecher.job(fixture)
        func processorTime() -> Double {
            var usage = rusage()
            getrusage(RUSAGE_SELF, &usage)
            return Double(usage.ru_utime.tv_sec + usage.ru_stime.tv_sec) + Double(usage.ru_utime.tv_usec + usage.ru_stime.tv_usec) / 1e6
        }
        let (start, before) = (ContinuousClock.now, processorTime())
        _ = try #require(await EventLog(leecher.client.start(job, resume: false)).finish(within: .seconds(600)))
        let (seconds, processor) = ((ContinuousClock.now - start).seconds, processorTime() - before)
        print("BENCH uTP: \(size) MiB in \(seconds) s: \(Double(size) / seconds) MiB/s, \(processor) s of processor time, both ends")
        await leecher.client.shutDown()
        await seeder.client.shutDown()
    }

    @Test func T26_transferThroughABadNetwork() async throws {
        let fixture = TorrentFixture.single("t26.bin", size: 6 * mebibyte + 5, trackers: elsewhere)
        let shim = DatagramShim(seed: 26, .init(loss: 0.05, duplication: 0.05, reordering: 0.1))
        let seeder = try client()
        try await seeder.seed(fixture)
        let port = try shim.join(try #require(seeder.client.portStatus.listening))
        let leecher = try client({ [port] })
        let job = try await leecher.job(fixture)
        let log = EventLog(leecher.client.start(job, resume: false))
        var largest = 0
        await eventually(within: .seconds(300)) {
            for connection in await leecher.client.utp.sizes + seeder.client.utp.sizes { largest = max(largest, connection) }
            return log.isOver
        }
        let finished = try #require(await log.finish())
        #expect(fixture.matches(URL(filePath: finished.partPath)))
        #expect(largest <= UTPConnection.maximumReceiveBuffer + 1_400)
        let counts = shim.counts
        #expect(counts.lost > 50 && counts.duplicated > 50 && counts.reordered > 50 && counts.blocked == 0)
        await leecher.client.shutDown()
        await seeder.client.shutDown()
    }

    @Test func T25_encryptedTransferOverUTP() async throws {
        let fixture = TorrentFixture.single("t25e.bin", size: 8 * mebibyte + 3, trackers: elsewhere)
        let seeder = try client(encryption: .require)
        let (job, _) = try await seeder.seed(fixture)
        let port = try #require(seeder.client.portStatus.listening)
        let leecher = try client({ [port] }, encryption: .require)
        let log = EventLog(leecher.client.start(try await leecher.job(fixture), resume: false))
        await eventually {
            let row = await self.transport(seeder, job.id).first
            return row?.transport == .utp && row?.isEncrypted == true
        }
        let finished = try #require(await log.finish())
        #expect(fixture.matches(URL(filePath: finished.partPath)))
        await leecher.client.shutDown()

        // A peer that only speaks plaintext is tried again, over uTP as well.
        await seeder.changeSettings { $0.torrentEncryption = .off }
        let second = try client({ [port] })
        let plain = EventLog(second.client.start(try await second.job(fixture), resume: false))
        await eventually { await self.transport(seeder, job.id).first.map { $0.transport == .utp && !$0.isEncrypted } ?? false }
        let again = try #require(await plain.finish())
        #expect(fixture.matches(URL(filePath: again.partPath)))
        await second.client.shutDown()
        await seeder.client.shutDown()
    }

    @Test func bothTransportsTogetherMakeOneConnection() async throws {
        let fixture = TorrentFixture.single("both.bin", size: 4 * mebibyte, trackers: elsewhere)
        let seeder = try client(tcp: true)
        let (job, _) = try await seeder.seed(fixture)
        let port = try #require(seeder.client.portStatus.listening)
        let leecher = try client({ [port] }, tcp: true)
        let log = EventLog(leecher.client.start(try await leecher.job(fixture), resume: false))
        var most = 0
        await eventually {
            most = max(most, await self.transport(seeder, job.id).count)
            return log.isOver
        }
        #expect(await log.finish() != nil && most <= 1)
        await leecher.client.shutDown()
        await seeder.client.shutDown()
    }

    @Test func eitherTransportAloneIsEnough() async throws {
        let fixture = TorrentFixture.single("alone.bin", size: mebibyte, trackers: elsewhere)
        for hasUTP in [true, false] {
            let seeder = try client(tcp: true) { $0.torrentUTPEnabled = hasUTP }
            let (job, _) = try await seeder.seed(fixture)
            let own = try #require(seeder.client.portStatus.listening)
            // Nothing takes TCP connections at the shim's port.
            let shim = DatagramShim(.init(delay: .milliseconds(1)))
            let port = hasUTP ? try shim.join(own) : own
            let leecher = try client({ [port] }, tcp: true)
            let log = EventLog(leecher.client.start(try await leecher.job(fixture), resume: false))
            await eventually { await self.transport(seeder, job.id).first?.transport == (hasUTP ? .utp : .tcp) }
            #expect(await log.finish() != nil)
            await leecher.client.shutDown()
            await seeder.client.shutDown()
        }
    }

    @Test func turningUTPOffClosesThePort() async throws {
        let fixture = TorrentFixture.single("off.bin", size: 100_000, trackers: elsewhere)
        let seeder = try client(tcp: true)
        try await seeder.seed(fixture)
        let port = try #require(seeder.client.portStatus.listening)
        #expect(await isOpen(seeder, port))
        await seeder.changeSettings { $0.torrentUTPEnabled = false }
        #expect(await isOpen(seeder, nil))
        await seeder.changeSettings { $0.torrentUTPEnabled = true }
        #expect(await isOpen(seeder, port))
        // Together with the DHT there is still one socket.
        await seeder.changeSettings { $0.torrentDHTEnabled = true }
        await eventually { seeder.client.dht?.nodePort != nil }
        #expect(await isOpen(seeder, port) && seeder.client.dht?.nodePort == port)
        await seeder.changeSettings { $0.torrentUTPEnabled = false }
        #expect(await isOpen(seeder, port))
        await seeder.client.shutDown()
        #expect(await isOpen(seeder, nil))
    }

    private func isOpen(_ client: TestClient, _ port: UInt16?) async -> Bool { await client.client.udp.port == port }
}

// MARK: - Which transport

/// Connects when told to, then hands out a handshake.
private final class FakeStream: ByteStream {
    private struct State {
        var opening: (@Sendable ((any Error)?) -> Void)?
        var isOpened = false
        var isClosed = false
        var written = Data()
        var answer: Data?
        var reading: (@Sendable (Data, Bool) -> Void)?
    }
    private let state = Mutex(State())
    let remote: PeerAddress
    let transport: TorrentProgress.PeerRow.Transport

    init(_ remote: PeerAddress, _ transport: TorrentProgress.PeerRow.Transport) {
        self.remote = remote
        self.transport = transport
    }

    var isOpened: Bool { state.withLock { $0.isOpened } }
    var isClosed: Bool { state.withLock { $0.isClosed } }
    var written: Data { state.withLock { $0.written } }

    func settle(_ error: (any Error)?) { state.withLock { $0.opening.take() }?(error) }

    func answer(_ data: Data) {
        let reading = state.withLock { state in
            if state.reading == nil { state.answer = data }
            return state.reading.take()
        }
        reading?(data, false)
    }

    func open(_ completion: @escaping @Sendable ((any Error)?) -> Void) {
        state.withLock { state in
            state.isOpened = true
            state.opening = completion
        }
    }

    func read(minimum: Int, maximum: Int, _ completion: @escaping @Sendable (Data, Bool) -> Void) {
        let answer = state.withLock { state in
            if state.answer == nil { state.reading = completion }
            return state.answer.take()
        }
        if let answer { completion(answer, false) }
    }

    func write(_ data: Data, _ completion: @escaping @Sendable (Bool) -> Void) {
        state.withLock { $0.written += data }
        completion(true)
    }

    func finishWriting() {}
    func close() { state.withLock { $0.isClosed = true } }
}

@Suite struct TransportChoiceTests {
    private struct Fixed: StreamConnecting {
        let stream: FakeStream
        func stream(to address: PeerAddress) -> (any ByteStream)? { stream }
    }

    private let clock = ManualClock()
    private let utp: FakeStream
    private let tcp: FakeStream
    private let greeting = PeerHandshake(capabilities: [], infoHash: Digest20(sha1: Data([1])), peerID: .random()).encoded
    private let answer = PeerHandshake(capabilities: [], infoHash: Digest20(sha1: Data([1])), peerID: .random()).encoded

    init() throws {
        let address = try #require(PeerAddress(host: "127.0.0.1", port: 9))
        utp = FakeStream(address, .utp)
        tcp = FakeStream(address, .tcp)
    }

    private func dial(_ way: DialingWay) throws -> any ByteStream {
        let utp = Fixed(stream: utp)
        let dialer = PeerDialer(connector: Fixed(stream: tcp), time: .make(clock), encryption: { .off }, utp: { utp })
        return try #require(dialer.stream(to: tcp.remote, torrent: Digest20(sha1: Data([1])), greeting: greeting, by: way))
    }

    /// What was opened, once this many tasks sleep on the clock.
    private func settled(_ condition: @escaping @Sendable () -> Bool) async { await eventually { condition() } }

    @Test func theFirstToConnectSpeaksAndTheOtherIsClosed() async throws {
        let stream = try dial(.together)
        let result = Mutex<Bool?>(nil)
        await withCheckedContinuation { continuation in
            stream.open { error in
                result.withLock { $0 = error == nil }
                continuation.resume()
            }
            Task {
                await settled { utp.isOpened && tcp.isOpened }
                tcp.settle(nil)
                await settled { !tcp.written.isEmpty }
                utp.settle(nil)
                for _ in 0..<50 { await Task.yield() }
                #expect(utp.written.isEmpty)
                tcp.answer(answer)
            }
        }
        #expect(result.withLock { $0 } == true && stream.transport == .tcp && utp.isClosed && !tcp.isClosed)
        #expect(await stream.take(68, 68).0 == answer)
        #expect(tcp.written == greeting)
        stream.close()
        #expect(tcp.isClosed)
    }

    @Test func theSecondTakesOverWhenTheFirstHangs() async throws {
        let stream = try dial(.together)
        let (done, finish) = AsyncStream<Bool>.makeStream()
        stream.open { finish.yield($0 == nil) }
        await settled { utp.isOpened && tcp.isOpened }
        tcp.settle(nil)
        await settled { !tcp.written.isEmpty }
        utp.settle(nil)
        // Its patience is one more sleeper than the time limits.
        for _ in 0..<200 where utp.written.isEmpty { await clock.advance(by: .milliseconds(100)) }
        #expect(utp.written == greeting)
        utp.answer(answer)
        for await isOpen in done {
            #expect(isOpen)
            break
        }
        #expect(stream.transport == .utp && tcp.isClosed && !utp.isClosed)
        stream.close()
    }

    @Test func knownUTPPeersAreTriedOverUTPFirst() async throws {
        let stream = try dial(.utpFirst)
        let (done, finish) = AsyncStream<Bool>.makeStream()
        stream.open { finish.yield($0 == nil) }
        await settled { utp.isOpened && clock.sleeperCount >= 2 }
        await clock.advance(by: RacingStream.headStart - .milliseconds(1))
        #expect(!tcp.isOpened)
        await clock.advance(by: .milliseconds(1))
        await settled { tcp.isOpened }
        // Both fail: so does the whole.
        utp.settle(POSIXError(.ECONNREFUSED))
        tcp.settle(POSIXError(.ECONNREFUSED))
        for await isOpen in done {
            #expect(!isOpen)
            break
        }
        #expect(utp.isClosed && tcp.isClosed)
    }

    @Test func aRefusedUTPAttemptDoesNotWaitForItsHeadStart() async throws {
        let stream = try dial(.utpFirst)
        stream.open { _ in }
        await settled { utp.isOpened }
        utp.settle(POSIXError(.ECONNREFUSED))
        await settled { tcp.isOpened }
        stream.close()
        await settled { tcp.isClosed }
    }
}
