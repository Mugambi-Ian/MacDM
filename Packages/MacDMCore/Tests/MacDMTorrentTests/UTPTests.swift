import Foundation
import MacDMModels
import MacDMTestSupport
import Synchronization
import Testing
@testable import MacDMTorrent

// uTP without a socket and without real time (spec/13 section 14).

private func bytes(_ hex: String) -> Data {
    let digits = Array(hex.filter { !$0.isWhitespace })
    return Data(stride(from: 0, to: digits.count, by: 2).map { UInt8(String(digits[$0...($0 + 1)]), radix: 16)! })
}

private final class Flag<Value: Sendable>: Sendable {
    private let state: Mutex<Value>
    init(_ value: Value) { state = Mutex(value) }
    var value: Value {
        get { state.withLock { $0 } }
        set { state.withLock { $0 = newValue } }
    }
}

/// One connection fed by hand.
private final class Side {
    let connection: UTPConnection
    var sent: [UTPPacket] = []

    init(_ connection: UTPConnection) {
        self.connection = connection
        settle()
    }

    /// Takes out what the connection wants to send, runs its callbacks.
    @discardableResult
    func settle() -> [UTPPacket] {
        let packets = connection.outgoing.map { UTPPacket($0)! }
        connection.outgoing = []
        let callbacks = connection.callbacks
        connection.callbacks = []
        for callback in callbacks { callback() }
        sent += packets
        return packets
    }

    func receive(_ packet: UTPPacket, _ now: Duration) -> [UTPPacket] {
        connection.receive(packet, now)
        connection.acknowledgeIfNeeded(now)
        return settle()
    }

    func write(_ data: Data, _ now: Duration) -> [UTPPacket] {
        connection.write(data, now) { _ in }
        return settle()
    }

    /// Connected, with `sequence` as the number of its next data packet, and `received` as the last from the peer.
    static func connected(next sequence: UInt16, received: UInt16, window: UInt32 = 1_000_000) -> Side {
        Side(UTPConnection(accepting: UTPPacket(kind: .syn, connectionID: 100, window: window, sequence: received), sequence: sequence, now: .zero))
    }
}

private func state(_ acknowledgement: UInt16, _ bits: String? = nil, window: UInt32 = 1_000_000, difference: UInt32 = 0) -> UTPPacket {
    UTPPacket(kind: .state, connectionID: 101, timestamp: 5, timestampDifference: difference, window: window, sequence: 501,
              acknowledgement: acknowledgement, selectiveAck: bits.map(bytes))
}

private func data(_ sequence: UInt16, _ text: String, acknowledging: UInt16) -> UTPPacket {
    UTPPacket(kind: .data, connectionID: 101, timestamp: 5, window: 1_000_000, sequence: sequence, acknowledgement: acknowledging, payload: Data(text.utf8))
}

// MARK: - Packets

@Test func T27_headerLayout() throws {
    // Typed in from the diagram in BEP 29.
    let syn = bytes("41 00 1234 00000001 00000000 00100000 0001 0000")
    #expect(UTPPacket(syn) == UTPPacket(kind: .syn, connectionID: 0x1234, timestamp: 1, window: 0x100000, sequence: 1))
    let selective = bytes("21 01 abcd 89abcdef 01234567 0000ffff fffe 7fff 00 04 05000080")
    let expected = UTPPacket(kind: .state, connectionID: 0xABCD, timestamp: 0x89AB_CDEF, timestampDifference: 0x0123_4567, window: 65_535,
                             sequence: 0xFFFE, acknowledgement: 0x7FFF, selectiveAck: bytes("05000080"))
    #expect(UTPPacket(selective) == expected)
    // An unknown extension before and after the known one is skipped.
    let chain = bytes("01 07 0001 00000000 00000000 00000000 0002 0003 01 03 aabbcc 09 04 01000000 00 00 68 69")
    #expect(UTPPacket(chain) == UTPPacket(kind: .data, connectionID: 1, sequence: 2, acknowledgement: 3, selectiveAck: bytes("01000000"), payload: Data("hi".utf8)))
    for packet in [syn, selective] { #expect(UTPPacket(packet)?.encoded == packet) }
    #expect(bytes("11 00 0001 00000000 00000000 00000000 0002 0003") == UTPPacket(kind: .fin, connectionID: 1, sequence: 2, acknowledgement: 3).encoded)
    #expect(UTPPacket(kind: .reset, connectionID: 1, sequence: 2).encoded.first == 0x31)

    let header = "0001 00000000 00000000 00000000 0002 0003"
    for bad in ["", "01", "40 00 \(header)", "42 00 \(header)", "51 00 \(header)", "f1 00 \(header)",
                // Data without data; a chain that ends too soon; bit fields of 0, 3 and too many bytes; two of them.
                "01 00 \(header)", "21 01 \(header)", "21 01 \(header) 00", "21 01 \(header) 00 00", "21 01 \(header) 00 03 010203",
                "21 01 \(header) 00 08 01020304", "21 01 \(header) 01 04 01020304 00 04 01020304"] {
        #expect(UTPPacket(bytes(bad)) == nil, "\(bad)")
    }
    // What belongs to the DHT is not ours, whatever follows.
    #expect(!UTPPacket.looksValid(Data("d1:ad2:id20:aaaaaaaaaaaaaaaaaaaae1:q4:ping1:t1:a1:y1:qe".utf8)))
}

@Test func T27_selectiveAckBits() {
    // Bit 0 of byte 0 is two after the acknowledged packet; the numbers wrap around.
    #expect(UTPPacket.sequences(in: bytes("01000000"), after: 10) == [12])
    #expect(UTPPacket.sequences(in: bytes("80010000"), after: 10) == [19, 20])
    #expect(UTPPacket.sequences(in: bytes("07000080"), after: 65_533) == [65_535, 0, 1, 30])
    #expect(UTPPacket.selectiveAck(for: [65_535, 0, 1, 30], after: 65_533) == bytes("07000080"))
    #expect(UTPPacket.selectiveAck(for: [44], after: 10) == bytes("0000000001000000"))
    #expect(UTPPacket.selectiveAck(for: [], after: 10) == nil)
    #expect(UTPPacket.selectiveAck(for: (2...3_000).map { UInt16($0) }, after: 0)?.count == 252)
    #expect(UInt16(2).distance(after: 65_534) == 4 && UInt16(65_534).distance(after: 2) == -4)
}

// MARK: - Traces

@Test func T27_connectionSetup() throws {
    let now = Duration.seconds(7)
    let opened = Flag<Bool?>(nil)
    let a = Side(UTPConnection(connectionID: 0xFFFF, now: now))
    a.connection.open(now) { opened.value = $0 == nil }
    let syn = try #require(a.settle().first)
    // The SYN carries the receive id, everything after it that plus one.
    #expect(syn.kind == .syn && syn.connectionID == 0xFFFF && syn.sequence == 1 && syn.timestamp == 7_000_000)
    let b = Side(UTPConnection(accepting: syn, sequence: 0, now: now + .milliseconds(40)))
    let answer = try #require(b.sent.first)
    #expect(answer.kind == .state && answer.connectionID == 0xFFFF && answer.sequence == 0 && answer.acknowledgement == 1)
    #expect(answer.timestampDifference == 40_000)
    // Lost, and asked for again: the same answer.
    #expect(b.receive(syn, now).first?.sequence == 0)
    #expect(a.receive(answer, now + .milliseconds(80)).isEmpty)
    #expect(opened.value == true && a.connection.state == .connected && a.connection.roundTrip == .milliseconds(80))

    let first = try #require(a.write(Data("hello".utf8), now).first)
    #expect(first.kind == .data && first.connectionID == 0 && first.sequence == 2 && first.acknowledgement == 65_535)
    let got = Flag(Data())
    b.connection.read(minimum: 5, maximum: 5, now) { data, _ in got.value = data }
    let reply = b.receive(first, now)
    #expect(got.value == Data("hello".utf8) && reply.map(\.kind) == [.state] && reply[0].acknowledgement == 2)
    // The first data of the accepting side has the number its answer to the SYN had.
    let back = try #require(b.write(Data("world".utf8), now).first)
    #expect(back.sequence == 0 && back.connectionID == 0xFFFF)
    a.connection.read(minimum: 1, maximum: 99, now) { data, _ in got.value = data }
    #expect(a.receive(back, now).first?.acknowledgement == 0)
    #expect(got.value == Data("world".utf8))
}

@Test func T27_receivingAcrossTheWrapWithGaps() throws {
    let side = Side.connected(next: 10, received: 65_533)
    let got = Flag(Data())
    side.connection.read(minimum: 5, maximum: 5, .zero) { data, _ in got.value = data }
    // 65534 is missing.
    #expect(side.receive(data(65_535, "b", acknowledging: 9), .zero).first?.selectiveAck == bytes("01000000"))
    let second = try #require(side.receive(data(1, "d", acknowledging: 9), .zero).first)
    #expect(second.acknowledgement == 65_533 && second.selectiveAck == bytes("05000000"))
    #expect(side.receive(data(0, "c", acknowledging: 9), .zero).first?.selectiveAck == bytes("07000000"))
    // Twice does no harm.
    #expect(side.receive(data(0, "x", acknowledging: 9), .zero).first?.selectiveAck == bytes("07000000"))
    #expect(side.connection.outOfOrderCount == 3 && got.value.isEmpty)
    let full = try #require(side.receive(data(65_534, "a", acknowledging: 9), .zero).first)
    #expect(full.acknowledgement == 1 && full.selectiveAck == nil)
    #expect(side.receive(data(2, "e", acknowledging: 9), .zero).first?.acknowledgement == 2)
    #expect(got.value == Data("abcde".utf8) && side.connection.bufferedBytes == 0)
}

@Test func T27_lossIsFoundThroughSelectiveAcks() throws {
    let side = Side.connected(next: 65_534, received: 500)
    // Fills the window: 2 packets. Acknowledging them makes it grow.
    let payload = Data(repeating: 7, count: 400_000)
    var packets = side.write(payload, .zero)
    #expect(packets.map(\.sequence) == [65_534, 65_535] && packets.allSatisfy { $0.payload.count == 1_400 })
    var now = Duration.milliseconds(10)
    packets = side.receive(state(65_535), now)
    for acknowledged in 0..<3 { packets = side.receive(state(packets.last!.sequence), now + .milliseconds(10 * acknowledged)) }
    now = .milliseconds(100)
    #expect(packets.count >= 5)
    let missing = packets[0].sequence
    let before = side.connection.congestion.window
    // Two later packets have arrived: not enough.
    #expect(!side.receive(state(missing &- 1, "03000000"), now).contains { $0.sequence == missing })
    // The third one is, and the window is halved.
    let after = side.receive(state(missing &- 1, "07000000"), now)
    #expect(after.first?.sequence == missing && after.first?.payload.count == 1_400)
    #expect(side.connection.congestion.window < before && side.connection.congestion.window >= before / 2)
    #expect(side.connection.retransmissions == 1)
    // Said again, it is not sent again.
    #expect(!side.receive(state(missing &- 1, "07000000"), now).contains { $0.sequence == missing })
    // Lost once more: three packets sent after the repetition get through.
    let window = side.connection.congestion.window
    let highest = UInt16(side.connection.outstandingCount) &+ missing &- 1
    let bits = UTPPacket.selectiveAck(for: (1...).lazy.map { missing &+ UInt16($0) }.prefix { $0 != highest &+ 1 }, after: missing &- 1)
    _ = side.receive(UTPPacket(kind: .state, connectionID: 101, window: 1_000_000, sequence: 501, acknowledgement: missing &- 1, selectiveAck: bits), now)
    let more = side.settle() + side.sent.suffix(8)
    let latest = more.map(\.sequence).filter { $0.distance(after: highest) > 0 }
    #expect(latest.count >= 3)
    let all = UTPPacket.selectiveAck(for: (1...UInt16(latest.max()!.distance(after: missing))).map { missing &+ $0 }, after: missing &- 1)
    let repeated = side.receive(UTPPacket(kind: .state, connectionID: 101, window: 1_000_000, sequence: 501, acknowledgement: missing &- 1, selectiveAck: all), now)
    #expect(repeated.first?.sequence == missing && side.connection.retransmissions == 2)
    // In the same round trip, the window is not halved a second time.
    #expect(side.connection.congestion.window >= window)
}

@Test func T27_threeDuplicateAcks() {
    let side = Side.connected(next: 10, received: 500)
    #expect(side.write(Data(repeating: 1, count: 2_800), .zero).map(\.sequence) == [10, 11])
    // Data packets with the same number are no sign of loss.
    for index in 0..<4 { #expect(!side.receive(data(501 + UInt16(index), "x", acknowledging: 9), .zero).contains { $0.kind == .data }) }
    #expect(!side.receive(state(9), .zero).contains { $0.kind == .data })
    #expect(!side.receive(state(9), .zero).contains { $0.kind == .data })
    #expect(side.receive(state(9), .zero).map(\.sequence) == [10])
    #expect(side.receive(state(9), .zero).isEmpty)
}

@Test func T27_timeoutsFollowTheRoundTrip() throws {
    let side = Side.connected(next: 10, received: 500)
    _ = side.write(Data(repeating: 1, count: 1_400), .zero)
    // Nothing measured yet: one second.
    #expect(side.connection.deadline == .seconds(1))
    _ = side.receive(state(10), .milliseconds(400))
    // 400 ms and a variance of 200: 1200 ms.
    _ = side.write(Data(repeating: 1, count: 9_000), .milliseconds(400))
    #expect(side.connection.deadline == .milliseconds(1_600))
    _ = side.receive(state(11), .milliseconds(800))
    // The variance falls by a quarter: 400 + 4 * 150.
    #expect(side.connection.deadline == .milliseconds(1_800))

    var now = Duration.milliseconds(1_799)
    side.connection.tick(now)
    #expect(side.settle().isEmpty)
    // One packet goes out again; each time without an answer the wait doubles, and from the second
    // time on new packets are smaller.
    var sizes: [Int] = []
    var waits: [Duration] = []
    for _ in 0..<5 {
        now = try #require(side.connection.deadline)
        side.connection.tick(now)
        #expect(side.settle().map(\.sequence) == [12])
        sizes.append(side.connection.packetSize)
        waits.append(try #require(side.connection.deadline) - now)
        #expect(side.connection.congestion.window == Double(side.connection.packetSize))
    }
    #expect(sizes == [1_400, 700, 350, 175, 150])
    #expect(waits.prefix(4) == [.seconds(2), .seconds(4), .seconds(8), .seconds(16)])
    // Silence for 60 s since the last answer ends it, with a reset that names the connection.
    while side.connection.state != .over {
        now = try #require(side.connection.deadline)
        side.connection.tick(now)
        side.settle()
    }
    #expect(now == .milliseconds(60_800))
    #expect(side.sent.last?.kind == .reset && side.sent.last?.connectionID == 100)

    // A quick peer does not make it hasty.
    let quick = Side.connected(next: 10, received: 500)
    _ = quick.write(Data("a".utf8), .zero)
    _ = quick.receive(state(10), .milliseconds(1))
    _ = quick.write(Data("b".utf8), .milliseconds(1))
    #expect(quick.connection.deadline == .milliseconds(501))
}

@Test func T27_windowsAreHonest() throws {
    // Sending: never more than the peer has room for, and a question now and then when it has none.
    let side = Side.connected(next: 10, received: 500, window: 2_000)
    #expect(side.write(Data(repeating: 1, count: 9_000), .zero).map(\.sequence) == [10])
    #expect(side.receive(state(10, window: 0), .zero).isEmpty)
    var now = try #require(side.connection.deadline)
    #expect(now == .milliseconds(500))
    side.connection.tick(now)
    #expect(side.settle().map(\.sequence) == [11])
    // The peer says no, for minutes. That is not loss, and it is not silence.
    for _ in 0..<100 {
        _ = side.receive(state(10, window: 0), now)
        now = try #require(side.connection.deadline)
        side.connection.tick(now)
        #expect(side.settle().filter { $0.kind == .data }.map(\.sequence) == [11])
    }
    #expect(now > .seconds(120) && side.connection.packetSize == 1_400 && side.connection.state == .connected)
    #expect(side.receive(state(10, window: 100_000), now).first?.sequence == 11)

    // Receiving: what is advertised is what is free, and more is not taken.
    let reader = Side.connected(next: 10, received: 0)
    let block = String(repeating: "x", count: 1_400)
    var sequence: UInt16 = 0
    var last = UTPConnection.maximumReceiveBuffer
    while last > 0 {
        sequence += 1
        let answer = try #require(reader.receive(data(sequence, block, acknowledging: 9), .zero).last)
        last = Int(answer.window)
        #expect(last == max(0, UTPConnection.maximumReceiveBuffer - Int(sequence) * 1_400) && answer.acknowledgement == sequence)
    }
    // One was let in over the limit, in case it filled a gap. The next one is not.
    #expect(reader.receive(data(sequence + 1, block, acknowledging: 9), .zero).last?.acknowledgement == sequence)
    #expect(reader.connection.bufferedBytes <= UTPConnection.maximumReceiveBuffer + 1_400)
    // Reading a little is not worth a packet; a quarter is.
    reader.connection.read(minimum: 1, maximum: 10_000, .zero) { _, _ in }
    #expect(reader.settle().isEmpty)
    reader.connection.read(minimum: 1, maximum: 300_000, .zero) { _, _ in }
    #expect(reader.settle().map(\.kind) == [.state])
}

@Test func T27_outOfOrderIsBounded() {
    let side = Side.connected(next: 10, received: 0)
    for sequence in 2...6_000 as ClosedRange<UInt16> { _ = side.receive(data(sequence, "x", acknowledging: 9), .zero) }
    #expect(side.connection.outOfOrderCount == 2_000)
    // Large ones are bounded by the buffer instead.
    let large = Side.connected(next: 10, received: 0)
    let block = String(repeating: "x", count: 1_400)
    for sequence in 2...2_000 as ClosedRange<UInt16> { _ = large.receive(data(sequence, block, acknowledging: 9), .zero) }
    #expect(large.connection.bufferedBytes <= UTPConnection.maximumReceiveBuffer)
    // The gap can still be filled.
    #expect(large.receive(data(1, block, acknowledging: 9), .zero).last?.acknowledgement == UInt16(UTPConnection.maximumReceiveBuffer / 1_400 + 1))
}

@Test func T27_strangeNumbersAreIgnored() {
    let side = Side.connected(next: 10, received: 500)
    _ = side.write(Data("abc".utf8), .zero)
    // Acknowledges what was never sent, or data from far away.
    #expect(side.receive(state(11), .zero).isEmpty && side.receive(state(40_000), .zero).isEmpty)
    #expect(side.receive(data(501, "x", acknowledging: 11), .zero).isEmpty)
    #expect(side.receive(data(5_000, "x", acknowledging: 9), .zero).isEmpty)
    #expect(side.connection.bufferedBytes == 0 && side.connection.outstandingCount == 1)
    // Bits for packets never sent mean nothing.
    _ = side.receive(state(9, "ffffffff"), .zero)
    #expect(side.connection.outstandingCount == 1 && side.connection.inFlight == 3)
}

@Test func T27_closing() throws {
    // FIN has a number, is repeated until answered, and waits for what is missing before it.
    let side = Side.connected(next: 10, received: 500)
    let ends = Flag<[(String, Bool)]>([])
    _ = side.write(Data("bye".utf8), .zero)
    side.connection.finishWriting(.zero)
    #expect(side.settle().map { [$0.kind.rawValue, UInt8($0.sequence)] } == [[1, 11]])
    side.connection.write(Data("late".utf8), .zero) { ends.value.append(("write", $0)) }
    side.settle()
    #expect(ends.value.map(\.1) == [false])
    side.connection.read(minimum: 100, maximum: 100, .zero) { data, isAtEnd in ends.value.append((String(decoding: data, as: UTF8.self), isAtEnd)) }
    let fin = UTPPacket(kind: .fin, connectionID: 101, window: 1_000_000, sequence: 503, acknowledgement: 9)
    #expect(side.receive(fin, .zero).first?.selectiveAck == bytes("02000000"))
    _ = side.receive(data(501, "o", acknowledging: 9), .zero)
    #expect(ends.value.count == 1)
    #expect(side.receive(data(502, "k", acknowledging: 9), .zero).first?.acknowledgement == 503)
    #expect(ends.value.last?.0 == "ok" && ends.value.last?.1 == true)
    #expect(side.connection.state == .connected)
    // Together they fit into the window of one packet.
    side.connection.tick(.seconds(1))
    #expect(side.settle().map(\.sequence) == [10, 11])
    _ = side.receive(state(11), .seconds(1))
    #expect(side.connection.state == .over && side.connection.deadline == nil)

    // Closing with everything delivered says so with FIN; with something under way, with RESET.
    let clean = Side.connected(next: 10, received: 500)
    clean.connection.close(.zero)
    #expect(clean.settle().map(\.kind) == [.fin] && clean.connection.isLingering)
    _ = clean.receive(state(10), .zero)
    #expect(clean.connection.state == .over)
    let abrupt = Side.connected(next: 10, received: 500)
    _ = abrupt.write(Data("x".utf8), .zero)
    abrupt.connection.close(.zero)
    #expect(abrupt.settle().map(\.kind) == [.reset] && abrupt.connection.state == .over)
    // Nobody answers the FIN: not for ever.
    let lonely = Side.connected(next: 10, received: 500)
    lonely.connection.close(.zero)
    while let deadline = lonely.connection.deadline { lonely.connection.tick(deadline) }
    lonely.settle()
    #expect(lonely.connection.state == .over && lonely.sent.last?.kind == .reset)

    // A reset ends everything that waits.
    let victim = Side.connected(next: 10, received: 500)
    let results = Flag<[Bool]>([])
    victim.connection.read(minimum: 1, maximum: 1, .zero) { _, isAtEnd in results.value.append(isAtEnd) }
    victim.connection.write(Data(repeating: 0, count: 50_000), .zero) { results.value.append(!$0) }
    _ = victim.receive(UTPPacket(kind: .reset, connectionID: 101, sequence: 1), .zero)
    #expect(results.value == [true, true] && victim.connection.state == .over)
}

@Test func T27_idleConnectionsStay() throws {
    let side = Side.connected(next: 10, received: 500)
    var now = Duration.zero
    // Nothing is waited for, so silence is fine; a packet every 29 s keeps routers awake.
    for _ in 0..<20 {
        now = try #require(side.connection.deadline)
        side.connection.tick(now)
        #expect(side.settle().map(\.kind) == [.state])
    }
    #expect(now == .seconds(29 * 20) && side.connection.state == .connected)
}

// MARK: - LEDBAT

@Test func T28_windowFollowsTheDelay() {
    var control = LEDBAT(window: 100_000, maximum: 1_400_000)
    // The clocks differ by nearly the whole range, so the samples wrap around.
    let offset = UInt32.max - 20_000
    func round(_ milliseconds: UInt32, _ minute: Int = 0) -> Double {
        let before = control.window
        for _ in 0..<LEDBAT.recentSamples { control.sample(offset &+ milliseconds * 1_000, now: .seconds(60 * minute)) }
        for _ in 0..<10 { control.acknowledged(Int(before / 10), isLimiting: true, packetSize: 1_400) }
        return control.window - before
    }
    // No queue: the full gain of 3,000 bytes in one round trip.
    #expect(abs(round(10) - 3_000) < 100)
    // Half the target: half of it. At the target: nothing.
    #expect(abs(round(60) - 1_500) < 60 && abs(round(110)) < 1)
    #expect(control.queueingDelay == 100_000)
    // Above it the window shrinks, never by more than it can grow.
    #expect(abs(round(160) + 1_500) < 60 && abs(round(2_000) + 3_000) < 150)
    // One late packet among others says nothing.
    _ = round(10)
    control.sample(offset &+ 900_000, now: .zero)
    #expect(control.queueingDelay == 0)
    // It does not grow when it was not used, and never falls below one packet.
    let unused = control.window
    control.acknowledged(1_400, isLimiting: false, packetSize: 1_400)
    #expect(control.window == unused)
    for _ in 0..<200 { _ = round(3_000) }
    #expect(control.window == 1_400)

    // The least delay of 13 minutes counts; after that the new, longer way is the normal one.
    _ = round(150, 12)
    #expect(control.queueingDelay == 140_000)
    _ = round(150, 13)
    #expect(control.queueingDelay == 0)
}

@Test func T28_lossHalvesOncePerRoundTrip() {
    var control = LEDBAT(window: 80_000, maximum: 1_400_000)
    #expect(control.lost(now: .seconds(1), roundTrip: .milliseconds(100), packetSize: 1_400) && control.window == 40_000)
    #expect(!control.lost(now: .milliseconds(1_099), roundTrip: .milliseconds(100), packetSize: 1_400) && control.window == 40_000)
    #expect(control.lost(now: .milliseconds(1_100), roundTrip: .milliseconds(100), packetSize: 1_400) && control.window == 20_000)
    for second in 2..<10 { control.lost(now: .seconds(second), roundTrip: .milliseconds(100), packetSize: 1_400) }
    #expect(control.window == 1_400)
}

/// Two connections with a made-up network and made-up time between them.
private final class UTPSimulation {
    struct Link {
        var delay = Duration.milliseconds(20)
        var loss = 0.0
        var duplication = 0.0
        /// This share of the packets takes up to 5 times as long.
        var reordering = 0.0
    }
    private struct Event { var at: Duration; var order: Int; var toB: Bool; var packet: Data }

    let a: UTPConnection
    var b: UTPConnection?
    var link: Link
    private(set) var now = Duration.zero
    private var random: SeededGenerator
    private var events: [Event] = []
    private var order = 0
    private(set) var largestBuffer = 0
    private(set) var largestOutOfOrder = 0
    private(set) var packets = 0
    private let serverSequence: UInt16
    private var targets: [ObjectIdentifier: Received] = [:]

    init(_ link: Link, seed: UInt64, sequences: (UInt16, UInt16) = (1, 77)) {
        self.link = link
        random = SeededGenerator(state: seed)
        serverSequence = sequences.1
        a = UTPConnection(connectionID: 9, sequence: sequences.0, now: .zero)
        a.open(now) { _ in }
        settle(a, toB: true)
    }

    func settle(_ connection: UTPConnection, toB: Bool) {
        for packet in connection.outgoing {
            packets += 1
            guard Double.random(in: 0..<1, using: &random) >= link.loss else { continue }
            for _ in 0..<(Double.random(in: 0..<1, using: &random) < link.duplication ? 2 : 1) {
                let isLate = Double.random(in: 0..<1, using: &random) < link.reordering
                order += 1
                events.append(Event(at: now + link.delay * (isLate ? Double.random(in: 1...5, using: &random) : 1), order: order, toB: toB, packet: packet))
            }
        }
        connection.outgoing = []
        let callbacks = connection.callbacks
        connection.callbacks = []
        for callback in callbacks { callback() }
        if let target = targets[ObjectIdentifier(connection)], target.begin() {
            connection.read(minimum: 1, maximum: 65_536, now) { target.add($0, $1) }
            return settle(connection, toB: toB)
        }
        largestBuffer = max(largestBuffer, connection.bufferedBytes)
        largestOutOfOrder = max(largestOutOfOrder, connection.outOfOrderCount)
    }

    func with(_ connection: UTPConnection, _ body: (UTPConnection) -> Void) {
        body(connection)
        settle(connection, toB: connection === a)
    }

    /// Runs until `isDone` or nothing is left to happen. False after `limit` of made-up time.
    func run(limit: Duration = .seconds(3_600), until isDone: () -> Bool) async -> Bool {
        var steps = 0
        while !isDone() {
            steps += 1
            if steps % 500 == 0 { await Task.yield() }
            let event = events.indices.min { (events[$0].at, events[$0].order) < (events[$1].at, events[$1].order) }
            let deadline = [a.deadline, b?.deadline].compactMap(\.self).min()
            guard let next = [event.map { events[$0].at }, deadline].compactMap(\.self).min(), next < limit else { return isDone() }
            now = max(now, next)
            guard let event, events[event].at <= next else {
                for connection in [a, b].compactMap(\.self) { with(connection) { $0.tick(now) } }
                continue
            }
            let arrived = events.remove(at: event)
            guard let packet = UTPPacket(arrived.packet) else { continue }
            if !arrived.toB {
                with(a) { $0.receive(packet, now); $0.acknowledgeIfNeeded(now) }
            } else if let b {
                with(b) { $0.receive(packet, now); $0.acknowledgeIfNeeded(now) }
            } else if packet.kind == .syn {
                b = UTPConnection(accepting: packet, sequence: serverSequence, now: now)
                settle(b!, toB: false)
            }
        }
        return true
    }

    /// Reads all the time, into `target`.
    func drain(_ connection: UTPConnection, into target: Received) {
        targets[ObjectIdentifier(connection)] = target
        settle(connection, toB: connection === a)
    }

    final class Received: Sendable {
        private struct State { var data = Data(); var isAtEnd = false; var isReading = false }
        private let state = Mutex(State())
        var data: Data { state.withLock { $0.data } }
        var isAtEnd: Bool { state.withLock { $0.isAtEnd } }

        /// True when the next read is due.
        func begin() -> Bool {
            state.withLock { state in
                guard !state.isReading, !state.isAtEnd else { return false }
                state.isReading = true
                return true
            }
        }

        func add(_ data: Data, _ isAtEnd: Bool) {
            state.withLock { state in
                state.data += data
                state.isAtEnd = isAtEnd
                state.isReading = false
            }
        }
    }
}

@Test func T28_aConnectionYieldsToAQueue() async throws {
    let simulation = UTPSimulation(.init(), seed: 28)
    #expect(await simulation.run { simulation.b != nil && simulation.a.state == .connected })
    let (a, b) = (simulation.a, try #require(simulation.b))
    simulation.with(a) { $0.write(Data(count: 40_000_000), simulation.now) { _ in } }
    let received = UTPSimulation.Received()
    func pass(_ time: Duration) async -> Double {
        let end = simulation.now + time
        simulation.drain(b, into: received)
        _ = await simulation.run { simulation.now >= end }
        return a.congestion.window
    }
    // Slow start: 40 ms per round trip, and twice as much in each.
    let start = a.congestion.window
    let early = await pass(.milliseconds(200))
    #expect(a.congestion.isStarting && early > start * 16 && early < start * 64)
    // A queue forms, which ends it. From here on the window follows the delay.
    simulation.link.delay = .milliseconds(170)
    let full = await pass(.seconds(1))
    #expect(!a.congestion.isStarting)
    let shrunk = await pass(.seconds(15))
    #expect(shrunk < full - 10_000)
    #expect(a.retransmissions == 0)
    simulation.link.delay = .milliseconds(20)
    // 3,000 bytes per round trip, not double.
    let grown = await pass(.seconds(2))
    #expect(grown > shrunk + 100_000 && grown < shrunk + 170_000)
}

@Test func T28_slowStartEndsWithTheFirstLossOrQueue() {
    func control() -> LEDBAT {
        var control = LEDBAT(window: 2_800, maximum: 1_400_000, startsSlowly: true)
        for _ in 0..<LEDBAT.recentSamples { control.sample(1_000, now: .zero) }
        return control
    }
    func round(_ control: inout LEDBAT) {
        let window = Int(control.window)
        for _ in 0..<10 { control.acknowledged(window / 10, isLimiting: true, packetSize: 1_400) }
    }
    // Twice as much each round trip, up to the maximum.
    var free = control()
    for step in 1...5 {
        round(&free)
        #expect(free.isStarting && abs(free.window - 2_800 * pow(2, Double(step))) < 100)
    }
    for _ in 0..<10 { round(&free) }
    #expect(free.window == 1_400_000)
    // Not while something else keeps us from sending.
    var idle = control()
    idle.acknowledged(1_400, isLimiting: false, packetSize: 1_400)
    #expect(idle.window == 2_800 && idle.isStarting)

    var lossy = control()
    for _ in 0..<4 { round(&lossy) }
    let before = lossy.window
    lossy.lost(now: .seconds(1), roundTrip: .milliseconds(40), packetSize: 1_400)
    #expect(!lossy.isStarting && lossy.window == before / 2)
    round(&lossy)
    #expect(lossy.window <= before / 2 + LEDBAT.gain + 1)

    var queued = control()
    for _ in 0..<4 { round(&queued) }
    for _ in 0..<LEDBAT.recentSamples { queued.sample(1_000 + UInt32(LEDBAT.target), now: .zero) }
    let reached = queued.window
    round(&queued)
    #expect(!queued.isStarting && queued.window == reached)

    // After a timeout it starts again, up to half of what was too much, and goes on slowly from there.
    var silent = free
    silent.timedOut(now: .seconds(2), packetSize: 1_400)
    #expect(silent.window == 1_400 && silent.isStarting)
    for _ in 0..<9 { round(&silent) }
    #expect(silent.window >= 699_000 && silent.window <= 700_000 + LEDBAT.gain)
    round(&silent)
    #expect(!silent.isStarting && silent.window <= 700_000 + 2 * LEDBAT.gain)
}

@Test func T26_everyByteArrivesWhateverTheNetworkDoes() async throws {
    var random = SeededGenerator(state: 26)
    for seed in 1...12 as ClosedRange<UInt64> {
        let link = UTPSimulation.Link(delay: .milliseconds(15), loss: seed == 1 ? 0 : 0.05, duplication: 0.05, reordering: 0.1)
        // Both sides pass the end of the sequence numbers.
        let simulation = UTPSimulation(link, seed: seed, sequences: (65_500, 65_400))
        try #require(await simulation.run { simulation.b != nil && simulation.a.state == .connected })
        let (a, b) = (simulation.a, try #require(simulation.b))
        let (up, down) = ((0..<700_000).map { _ in UInt8.random(in: .min ... .max, using: &random) }, (0..<300_000).map { _ in UInt8.random(in: .min ... .max, using: &random) })
        let (atA, atB) = (UTPSimulation.Received(), UTPSimulation.Received())
        simulation.drain(a, into: atA)
        simulation.drain(b, into: atB)
        for (connection, bytes) in [(a, up), (b, down)] {
            for start in stride(from: 0, to: bytes.count, by: 16_397) {
                simulation.with(connection) { $0.write(Data(bytes[start..<min(start + 16_397, bytes.count)]), simulation.now) { _ in } }
            }
            simulation.with(connection) { $0.finishWriting(simulation.now) }
        }
        #expect(await simulation.run { a.state == .over && b.state == .over }, "seed \(seed)")
        #expect(atB.data == Data(up) && atA.data == Data(down) && atA.isAtEnd && atB.isAtEnd, "seed \(seed)")
        #expect(simulation.largestBuffer <= UTPConnection.maximumReceiveBuffer && simulation.largestOutOfOrder <= UTPConnection.maximumOutstanding)
        if seed > 1 { #expect(a.retransmissions > 0) }
    }
}
