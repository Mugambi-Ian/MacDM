import Foundation

/// One uTP connection (BEP 29): the protocol alone, without a socket or a clock. Its owner hands in
/// packets, the time, and the calls of a byte stream, then sends `outgoing` and runs `callbacks`.
///
/// The reply to a SYN carries the number of the first data packet to come, as all common clients
/// have it. The diagram in BEP 29 counts the reply as a packet of its own; that would lose the first
/// data packet to and from those clients.
final class UTPConnection {
    enum State { case idle, connecting, connected, over }

    static let largestPayload = 1_400
    static let smallestPayload = 150
    /// Sent and not acknowledged. Less than what common clients keep out of order, and a power of 2
    /// more than fits into `slots`.
    static let maximumOutstanding = 1_000
    /// Received beyond a gap (spec/13 section 14.7).
    static let maximumOutOfOrder = 2_000
    static let maximumReceiveBuffer = 1024 * 1024
    static let initialTimeout = Duration.seconds(1)
    static let minimumTimeout = Duration.milliseconds(500)
    static let maximumTimeout = Duration.seconds(30)
    /// While the other side has no room, it is asked this often at least.
    static let maximumProbeInterval = Duration.seconds(5)
    static let silenceLimit = Duration.seconds(60)
    /// Routers forget a mapping that is not used.
    static let keepAliveInterval = Duration.seconds(29)
    /// How long a closed connection waits for the answer to its FIN.
    static let lingerLimit = Duration.seconds(10)
    static let duplicateLimit = 3
    /// So many packets in a row without a timeout make the packets larger again.
    static let packetsBeforeGrowth = 256

    private struct Sent {
        var kind: UTPPacket.Kind
        var payload: Data
        var sentAt: Duration = .zero
        /// Position among all transmissions. A packet that is sent again gets a new one.
        var order = 0
        var transmissions = 0
        /// Named in a selective acknowledgement.
        var isAcknowledged = false
        /// To be sent again.
        var isLost = false
        /// How many packets sent after this one have arrived.
        var overtaken = 0
    }

    private struct Write {
        var data: Data
        var position = 0
        var completion: @Sendable (Bool) -> Void
    }

    private struct Read {
        var minimum: Int
        var maximum: Int
        var completion: @Sendable (Data, Bool) -> Void
    }

    let isInitiator: Bool
    /// In packets to us.
    let receiveID: UInt16
    /// In packets from us, except the SYN.
    let sendID: UInt16
    private(set) var state = State.idle

    /// To be sent, in this order.
    var outgoing: [Data] = []
    /// To be run once this object is at rest.
    var callbacks: [() -> Void] = []

    // Sending.
    private var next: UInt16
    /// The first packet not acknowledged. `next` when there is none.
    private var oldest: UInt16
    private let first: UInt16
    private var slots = [Sent?](repeating: nil, count: 1_024)
    private var transmissions = 0
    private var writes: [Write] = []
    private var firstWrite = 0
    /// Bytes given to us and not yet in a packet.
    private(set) var unsent = 0
    /// Bytes believed to be on their way.
    private(set) var inFlight = 0
    /// Bytes the other side has not confirmed, lost ones included.
    private(set) var unconfirmed = 0
    private var lostCount = 0
    private var sendsLostPacketAnyway = false
    private(set) var packetSize = UTPConnection.largestPayload
    private(set) var peerWindow = 0
    private(set) var congestion = LEDBAT(window: UTPConnection.largestPayload * 2,
                                         maximum: UTPConnection.maximumOutstanding * UTPConnection.largestPayload, startsSlowly: true)
    private var duplicates = 0
    private(set) var roundTrip: Duration?
    private var variance = Duration.zero
    private(set) var timeouts = 0
    private var acknowledgedSinceTimeout = 0
    /// Since when we wait for an acknowledgement. nil: nothing to wait for.
    private var waitingSince: Duration?
    private var probeAt: Duration?
    private var probes = 0
    private var wantsFinish = false
    private var hasSentFinish = false

    // Receiving.
    private(set) var received: UInt16 = 0
    private var early: [UInt16: Data] = [:]
    private var earlyBytes = 0
    private var buffer = Data()
    private var read: Read?
    private var remoteEnd: UInt16?
    private(set) var isAtEnd = false
    private var advertised = 0
    private(set) var needsAcknowledgement = false
    /// What we advertise at most. Lowered when there are many connections.
    var receiveCapacity = UTPConnection.maximumReceiveBuffer
    private var delayOfPeer: UInt32 = 0
    private(set) var hasReceivedData = false

    private var opening: (@Sendable ((any Error)?) -> Void)?
    private var lastHeard: Duration
    private var lastSent: Duration
    private var lingersUntil: Duration?

    // For tests.
    private(set) var retransmissions = 0
    var outOfOrderCount: Int { early.count }
    var bufferedBytes: Int { buffer.count + earlyBytes }
    var outstandingCount: Int { Int(next &- oldest) }
    var isLingering: Bool { lingersUntil != nil }

    /// An outgoing connection. `connectionID` and the one after it must be free at this address.
    init(connectionID: UInt16, sequence: UInt16 = 1, now: Duration) {
        isInitiator = true
        receiveID = connectionID
        sendID = connectionID &+ 1
        (next, oldest, first) = (sequence, sequence, sequence)
        (lastHeard, lastSent) = (now, now)
    }

    /// The answer to a SYN. `sequence` should be random.
    init(accepting syn: UTPPacket, sequence: UInt16, now: Duration) {
        isInitiator = false
        receiveID = syn.connectionID &+ 1
        sendID = syn.connectionID
        (next, oldest, first) = (sequence, sequence, sequence)
        (lastHeard, lastSent) = (now, now)
        received = syn.sequence
        peerWindow = Int(syn.window)
        state = .connected
        delayOfPeer = Self.microseconds(now) &- syn.timestamp
        sendState(now)
    }

    static func microseconds(_ time: Duration) -> UInt32 {
        let parts = time.components
        return UInt32(truncatingIfNeeded: parts.seconds &* 1_000_000 &+ parts.attoseconds / 1_000_000_000_000)
    }

    // MARK: The calls of a byte stream

    func open(_ now: Duration, _ completion: @escaping @Sendable ((any Error)?) -> Void) {
        guard isInitiator, state == .idle else {
            let error: (any Error)? = state == .over ? POSIXError(.ECONNABORTED) : nil
            callbacks.append { completion(error) }
            return
        }
        state = .connecting
        opening = completion
        lastHeard = now
        enqueue(.syn, Data())
        transmit(first, now)
    }

    func read(minimum: Int, maximum: Int, _ now: Duration, _ completion: @escaping @Sendable (Data, Bool) -> Void) {
        guard read == nil, maximum > 0 else {
            callbacks.append { completion(Data(), true) }
            return
        }
        read = Read(minimum: min(max(minimum, 1), maximum), maximum: maximum, completion: completion)
        serveRead()
        // A window that has opened is news; every byte of it is not.
        if state == .connected, !isAtEnd, advertised < receiveCapacity / 2, freeSpace - advertised >= receiveCapacity / 4 { sendState(now) }
    }

    func write(_ data: Data, _ now: Duration, _ completion: @escaping @Sendable (Bool) -> Void) {
        guard state != .over, !wantsFinish else {
            callbacks.append { completion(false) }
            return
        }
        guard !data.isEmpty else {
            callbacks.append { completion(true) }
            return
        }
        writes.append(Write(data: data, completion: completion))
        unsent += data.count
        pump(now)
    }

    func finishWriting(_ now: Duration) {
        guard state != .over, !wantsFinish else { return }
        wantsFinish = true
        pump(now)
    }

    /// Orderly when everything written has arrived, or its delivery was asked for with
    /// `finishWriting`; otherwise the other side is told that the rest will not come.
    func close(_ now: Duration) {
        guard state != .over, lingersUntil == nil else { return }
        guard state == .connected, wantsFinish || (unsent == 0 && unconfirmed == 0) else { return abort(now, POSIXError(.ECONNABORTED)) }
        wantsFinish = true
        lingersUntil = now + Self.lingerLimit
        buffer = Data()
        early = [:]
        earlyBytes = 0
        if let read = read.take() { callbacks.append { read.completion(Data(), true) } }
        pump(now)
        endIfDone()
    }

    /// Ends at once and tells the other side.
    func abort(_ now: Duration, _ error: any Error) {
        guard state != .over else { return }
        if state != .idle {
            send(UTPPacket(kind: .reset, connectionID: sendID, sequence: next, acknowledgement: received), now)
        }
        end(error)
    }

    private func end(_ error: any Error) {
        state = .over
        if let opening = opening.take() { callbacks.append { opening(error) } }
        serveRead()
        for write in writes[firstWrite...] { callbacks.append { write.completion(false) } }
        writes = []
        firstWrite = 0
        unsent = 0
        early = [:]
        earlyBytes = 0
        slots = []
        waitingSince = nil
    }

    // MARK: Time

    private var timeout: Duration {
        let base = roundTrip.map { max($0 + variance * 4, Self.minimumTimeout) } ?? Self.initialTimeout
        return min(base * (1 << min(timeouts, 6)), Self.maximumTimeout)
    }

    private var timeoutAt: Duration? {
        waitingSince.map { $0 + (isPeerFull ? min(timeout, Self.maximumProbeInterval) : timeout) }
    }

    /// When `tick` has something to do. It may be called earlier.
    var deadline: Duration? {
        guard state == .connecting || state == .connected else { return nil }
        let silence = waitingSince == nil ? nil : lastHeard + Self.silenceLimit
        let keepAlive = state == .connected ? lastSent + Self.keepAliveInterval : nil
        return [timeoutAt, probeAt, silence, lingersUntil, keepAlive].compactMap(\.self).min()
    }

    func tick(_ now: Duration) {
        guard state == .connecting || state == .connected else { return }
        if waitingSince != nil, now - lastHeard >= Self.silenceLimit { return abort(now, POSIXError(.ETIMEDOUT)) }
        if let lingersUntil, now >= lingersUntil { return abort(now, POSIXError(.ETIMEDOUT)) }
        if let timeoutAt, now >= timeoutAt { timedOut(now) }
        if let probeAt, now >= probeAt {
            self.probeAt = nil
            probes += 1
            sendNew(min(packetSize, unsent), now)
        }
        if state == .connected, now - lastSent >= Self.keepAliveInterval { sendState(now) }
    }

    /// What waits for an answer waits because the other side has no room for it, not because the
    /// network lost it.
    private var isPeerFull: Bool {
        guard state == .connected, outstandingCount == 1, let packet = slots[slot(oldest)], packet.kind == .data else { return false }
        return peerWindow < packet.payload.count
    }

    private func timedOut(_ now: Duration) {
        waitingSince = now
        let isPeerFull = isPeerFull
        timeouts += 1
        acknowledgedSinceTimeout = 0
        if state == .connected, !isPeerFull {
            // Once is bad luck. Twice in a row may mean that packets of this size do not get through.
            if timeouts >= 2 { packetSize = max(Self.smallestPayload, packetSize / 2) }
            congestion.timedOut(now: now, packetSize: packetSize)
        }
        duplicates = 0
        var sequence = oldest
        while sequence != next {
            markLost(sequence)
            sequence &+= 1
        }
        pump(now)
    }

    // MARK: Sending

    private func slot(_ sequence: UInt16) -> Int { Int(sequence) & 1_023 }

    private func enqueue(_ kind: UTPPacket.Kind, _ payload: Data) {
        slots[slot(next)] = Sent(kind: kind, payload: payload)
        next &+= 1
        unconfirmed += payload.count
    }

    /// Sends a packet that has its number, for the first time or again.
    private func transmit(_ sequence: UInt16, _ now: Duration) {
        guard var packet = slots[slot(sequence)] else { return }
        if packet.transmissions > 0 { retransmissions += 1 }
        if packet.isLost {
            packet.isLost = false
            lostCount -= 1
        }
        transmissions += 1
        packet.order = transmissions
        packet.transmissions += 1
        packet.sentAt = now
        packet.overtaken = 0
        slots[slot(sequence)] = packet
        inFlight += packet.payload.count
        if waitingSince == nil {
            waitingSince = now
            // Silence only counts from when there was something to answer.
            lastHeard = max(lastHeard, now)
        }
        send(UTPPacket(kind: packet.kind, connectionID: packet.kind == .syn ? receiveID : sendID, sequence: sequence, acknowledgement: received,
                       payload: packet.payload), now)
    }

    private func send(_ packet: UTPPacket, _ now: Duration) {
        var packet = packet
        packet.timestamp = Self.microseconds(now)
        packet.timestampDifference = delayOfPeer
        advertised = freeSpace
        packet.window = UInt32(advertised)
        outgoing.append(packet.encoded)
        lastSent = now
        // Data acknowledges too, but only a packet of its own can say what lies beyond a gap.
        if packet.kind == .state || (early.isEmpty && (remoteEnd == nil || isAtEnd)) { needsAcknowledgement = false }
    }

    private func sendState(_ now: Duration) {
        send(UTPPacket(kind: .state, connectionID: sendID, sequence: next, acknowledgement: received, selectiveAck: selectiveAck), now)
    }

    /// Call after handing in everything that has arrived together.
    func acknowledgeIfNeeded(_ now: Duration) {
        if needsAcknowledgement, state == .connected { sendState(now) }
    }

    /// Sends what may be sent now.
    private func pump(_ now: Duration) {
        guard state == .connected || state == .connecting else { return }
        if lostCount > 0 {
            var sequence = oldest
            while sequence != next, lostCount > 0 {
                if let packet = slots[slot(sequence)], packet.isLost {
                    guard sendsLostPacketAnyway || inFlight == 0 || Double(inFlight + packet.payload.count) <= congestion.window else { return }
                    sendsLostPacketAnyway = false
                    transmit(sequence, now)
                }
                sequence &+= 1
            }
        }
        sendsLostPacketAnyway = false
        guard state == .connected else { return }
        while unsent > 0, outstandingCount < Self.maximumOutstanding {
            let count = min(packetSize, unsent)
            guard Double(inFlight + count) <= congestion.window else { break }
            guard unconfirmed + count <= peerWindow else {
                // The news of a larger window may get lost, so we have to ask.
                if outstandingCount == 0, probeAt == nil { probeAt = now + min(timeout * (1 << min(probes, 6)), Self.maximumProbeInterval) }
                break
            }
            probes = 0
            sendNew(count, now)
        }
        if wantsFinish, !hasSentFinish, unsent == 0, outstandingCount < Self.maximumOutstanding {
            hasSentFinish = true
            enqueue(.fin, Data())
            transmit(next &- 1, now)
        }
    }

    /// Makes one packet of the next `count` bytes.
    private func sendNew(_ count: Int, _ now: Duration) {
        guard count > 0, count <= unsent else { return }
        probeAt = nil
        var payload = Data(capacity: count)
        while payload.count < count {
            let write = writes[firstWrite]
            let part = min(count - payload.count, write.data.count - write.position)
            let start = write.data.startIndex + write.position
            payload.append(write.data[start..<(start + part)])
            writes[firstWrite].position += part
            if write.position + part == write.data.count {
                callbacks.append { write.completion(true) }
                writes[firstWrite].data = Data()
                firstWrite += 1
            }
        }
        if firstWrite == writes.count || firstWrite > 64 {
            writes.removeFirst(firstWrite)
            firstWrite = 0
        }
        unsent -= count
        enqueue(.data, payload)
        transmit(next &- 1, now)
    }

    // MARK: Receiving

    /// A packet with our id from the right address.
    func receive(_ packet: UTPPacket, _ now: Duration) {
        switch packet.kind {
        case .syn:
            // Our answer got lost.
            guard !isInitiator, state == .connected, !hasReceivedData, packet.sequence == received else { return }
            delayOfPeer = Self.microseconds(now) &- packet.timestamp
            send(UTPPacket(kind: .state, connectionID: sendID, sequence: first, acknowledgement: received), now)
            return
        case .reset:
            if state != .over { end(POSIXError(state == .connecting ? .ECONNREFUSED : .ECONNRESET)) }
            return
        case .state, .data, .fin: break
        }
        switch state {
        case .idle, .over: return
        case .connecting:
            // Data that overtook the answer to our SYN is sent again; only the answer says where the
            // numbers begin.
            guard packet.kind == .state, packet.acknowledgement == first else { return }
            state = .connected
            received = packet.sequence &- 1
            if let opening = opening.take() { callbacks.append { opening(nil) } }
        case .connected: break
        }

        // Numbers far from ours do not belong to this connection.
        let ahead = packet.acknowledgement.distance(after: oldest &- 1)
        guard ahead <= outstandingCount, ahead >= -Self.maximumOutOfOrder else { return }
        lastHeard = now
        delayOfPeer = Self.microseconds(now) &- packet.timestamp
        if packet.timestampDifference != 0 { congestion.sample(packet.timestampDifference, now: now) }
        if ahead >= 0 {
            let wasFull = isPeerFull
            peerWindow = Int(packet.window)
            acknowledge(packet, ahead, now)
            if wasFull, outstandingCount == 1, !isPeerFull {
                // There is room now for the packet that was refused.
                timeouts = 0
                markLost(oldest)
            }
        }
        switch packet.kind {
        case .data: receiveData(packet, now)
        case .fin: receiveEnd(packet)
        default: break
        }
        guard state == .connected else { return }
        pump(now)
        endIfDone()
    }

    private func acknowledge(_ packet: UTPPacket, _ count: Int, _ now: Duration) {
        let wasLimiting = Double(inFlight + packetSize) > congestion.window
        var bytes = 0
        /// Of the packets that have now arrived.
        var orders: [Int] = []
        var highest: UInt16?

        func arrived(_ sequence: UInt16) {
            guard let sent = slots[slot(sequence)], !sent.isAcknowledged else { return }
            if sent.isLost { lostCount -= 1 } else { inFlight -= sent.payload.count }
            unconfirmed -= sent.payload.count
            bytes += sent.payload.count
            orders.append(sent.order)
            // It is not known which transmission of a repeated packet was the one that arrived.
            if sent.transmissions == 1 { measured(now - sent.sentAt) }
            slots[slot(sequence)]?.isAcknowledged = true
            slots[slot(sequence)]?.isLost = false
            slots[slot(sequence)]?.payload = Data()
        }

        for _ in 0..<count {
            arrived(oldest)
            slots[slot(oldest)] = nil
            oldest &+= 1
        }
        if let bits = packet.selectiveAck {
            for sequence in UTPPacket.sequences(in: bits, after: packet.acknowledgement) {
                // Bits for packets never sent, or confirmed since, mean nothing.
                guard sequence.distance(after: oldest) >= 0, sequence.distance(after: next) < 0 else { continue }
                arrived(sequence)
                highest = sequence
            }
        }

        let isDuplicate = count == 0 && packet.kind == .state && packet.selectiveAck == nil && outstandingCount > 0
            && packet.acknowledgement == oldest &- 1 && !isPeerFull
        if isDuplicate { duplicates += 1 } else if count > 0 { duplicates = 0 }

        if !orders.isEmpty {
            timeouts = 0
            waitingSince = outstandingCount == 0 ? nil : now
            acknowledgedSinceTimeout += orders.count
            if acknowledgedSinceTimeout >= Self.packetsBeforeGrowth, packetSize < Self.largestPayload {
                acknowledgedSinceTimeout = 0
                packetSize = min(packetSize * 2, Self.largestPayload)
            }
            congestion.acknowledged(bytes, isLimiting: wasLimiting, packetSize: packetSize)
            congestion.fit(packetSize: packetSize)
        }

        var hasLoss = false
        if let highest {
            // Lost: 3 packets that were sent later have arrived. This also finds packets that were
            // lost a second time.
            orders.sort()
            var sequence = oldest
            while sequence != highest {
                if let sent = slots[slot(sequence)], !sent.isAcknowledged, !sent.isLost {
                    let later = orders.count - orders.partitioningIndex { $0 > sent.order }
                    slots[slot(sequence)]?.overtaken += later
                    if sent.overtaken + later >= Self.duplicateLimit {
                        markLost(sequence)
                        hasLoss = true
                    }
                }
                sequence &+= 1
            }
        }
        if duplicates == Self.duplicateLimit, slots[slot(oldest)]?.isAcknowledged == false {
            markLost(oldest)
            hasLoss = true
        }
        if hasLoss, congestion.lost(now: now, roundTrip: roundTrip ?? Self.initialTimeout, packetSize: packetSize) { sendsLostPacketAnyway = true }
    }

    private func markLost(_ sequence: UInt16) {
        guard let sent = slots[slot(sequence)], !sent.isAcknowledged, !sent.isLost else { return }
        slots[slot(sequence)]?.isLost = true
        lostCount += 1
        inFlight -= sent.payload.count
    }

    private func measured(_ sample: Duration) {
        let sample = max(sample, .zero)
        guard let average = roundTrip else {
            roundTrip = sample
            variance = sample / 2
            return
        }
        let difference = average > sample ? average - sample : sample - average
        variance += (difference - variance) / 4
        roundTrip = average + (sample - average) / 8
    }

    private var freeSpace: Int { max(0, receiveCapacity - buffer.count - earlyBytes) }

    private func receiveData(_ packet: UTPPacket, _ now: Duration) {
        let distance = packet.sequence.distance(after: received)
        guard distance >= -Self.maximumOutOfOrder, distance <= Self.maximumOutOfOrder + 1 else { return }
        // Nobody will read this.
        guard lingersUntil == nil || distance <= 0 else { return abort(now, POSIXError(.ECONNABORTED)) }
        // Old, or no room for it: the sender learns where we are.
        needsAcknowledgement = true
        guard distance > 0, !isAtEnd, early[packet.sequence] == nil else { return }
        if let remoteEnd, packet.sequence.distance(after: remoteEnd) >= 0 { return }
        let buffered = bufferedBytes
        if distance > 1 {
            guard early.count < Self.maximumOutOfOrder, buffered + packet.payload.count <= Self.maximumReceiveBuffer else { return }
            hasReceivedData = true
            early[packet.sequence] = packet.payload
            earlyBytes += packet.payload.count
            return
        }
        // One packet more than fits, because it may be the one that everything behind it waits for.
        guard buffered <= Self.maximumReceiveBuffer else { return }
        hasReceivedData = true
        buffer.append(packet.payload)
        received = packet.sequence
        takeEarly()
        serveRead()
    }

    private func receiveEnd(_ packet: UTPPacket) {
        let distance = packet.sequence.distance(after: received)
        guard distance >= -Self.maximumOutOfOrder, distance <= Self.maximumOutOfOrder + 1 else { return }
        needsAcknowledgement = true
        guard distance > 0, remoteEnd == nil else { return }
        remoteEnd = packet.sequence
        for (sequence, data) in early where sequence.distance(after: packet.sequence) >= 0 {
            early[sequence] = nil
            earlyBytes -= data.count
        }
        takeEarly()
        serveRead()
    }

    /// Moves on over what is there already.
    private func takeEarly() {
        while let data = early.removeValue(forKey: received &+ 1) {
            earlyBytes -= data.count
            buffer.append(data)
            received &+= 1
        }
        if !isAtEnd, remoteEnd == received &+ 1 {
            received &+= 1
            isAtEnd = true
        }
    }

    private var selectiveAck: Data? {
        var sequences = Array(early.keys)
        if let remoteEnd, !isAtEnd { sequences.append(remoteEnd) }
        return sequences.isEmpty ? nil : UTPPacket.selectiveAck(for: sequences, after: received)
    }

    private func serveRead() {
        let isEnd = isAtEnd || state == .over
        guard let read, buffer.count >= read.minimum || isEnd else { return }
        self.read = nil
        let data = Data(buffer.prefix(read.maximum))
        buffer = data.count == buffer.count ? Data() : Data(buffer.dropFirst(data.count))
        let isLast = isEnd && buffer.isEmpty
        callbacks.append { read.completion(data, isLast) }
    }

    /// Both directions are closed, or ours is and nobody reads the other.
    private func endIfDone() {
        guard state == .connected, hasSentFinish, outstandingCount == 0, isAtEnd || lingersUntil != nil else { return }
        // The other side's FIN wants its answer first.
        if needsAcknowledgement { outgoing.append(contentsOf: finalState()) }
        end(POSIXError(.ENOTCONN))
    }

    private func finalState() -> [Data] {
        needsAcknowledgement = false
        return [UTPPacket(kind: .state, connectionID: sendID, timestamp: Self.microseconds(lastHeard), timestampDifference: delayOfPeer,
                          window: UInt32(freeSpace), sequence: next, acknowledgement: received).encoded]
    }
}

extension Array {
    /// In an array sorted by it, the first index where `predicate` holds.
    fileprivate func partitioningIndex(where predicate: (Element) -> Bool) -> Int {
        var (low, high) = (0, count)
        while low < high {
            let middle = (low + high) / 2
            if predicate(self[middle]) { high = middle } else { low = middle + 1 }
        }
        return low
    }
}
