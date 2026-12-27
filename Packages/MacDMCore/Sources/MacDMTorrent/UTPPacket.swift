import Foundation

/// One uTP datagram, version 1 (BEP 29). All numbers are big-endian.
struct UTPPacket: Sendable, Equatable {
    enum Kind: UInt8, Sendable { case data = 0, fin, state, reset, syn }

    static let headerLength = 20
    static let version: UInt8 = 1
    /// Longest bit field: its length is one byte and a multiple of 4.
    static let maximumSelectiveAck = 252
    private static let selectiveAckExtension: UInt8 = 1

    var kind: Kind
    var connectionID: UInt16
    /// Microseconds of the sender's clock.
    var timestamp: UInt32 = 0
    /// How long the last packet from the other side was on its way, by two clocks that do not agree.
    var timestampDifference: UInt32 = 0
    /// Free bytes in the sender's receive buffer.
    var window: UInt32 = 0
    var sequence: UInt16
    var acknowledgement: UInt16 = 0
    /// What has arrived beyond a gap. Bit 0 of byte 0 stands for `acknowledgement + 2`.
    var selectiveAck: Data?
    var payload = Data()

    init(kind: Kind, connectionID: UInt16, timestamp: UInt32 = 0, timestampDifference: UInt32 = 0, window: UInt32 = 0, sequence: UInt16,
         acknowledgement: UInt16 = 0, selectiveAck: Data? = nil, payload: Data = Data()) {
        self.kind = kind
        self.connectionID = connectionID
        self.timestamp = timestamp
        self.timestampDifference = timestampDifference
        self.window = window
        self.sequence = sequence
        self.acknowledgement = acknowledgement
        self.selectiveAck = selectiveAck
        self.payload = payload
    }

    /// Whether the first byte is that of a version 1 packet. A bencoded dictionary never passes.
    static func looksValid(_ packet: Data) -> Bool {
        guard packet.count >= headerLength, let first = packet.first else { return false }
        return first & 0x0F == version && Kind(rawValue: first >> 4) != nil
    }

    /// nil when malformed.
    init?(_ packet: Data) {
        guard Self.looksValid(packet) else { return nil }
        let parsed: (UTPPacket, Int)? = packet.withUnsafeBytes { bytes in
            func short(_ offset: Int) -> UInt16 { UInt16(bigEndian: bytes.loadUnaligned(fromByteOffset: offset, as: UInt16.self)) }
            func word(_ offset: Int) -> UInt32 { UInt32(bigEndian: bytes.loadUnaligned(fromByteOffset: offset, as: UInt32.self)) }
            guard let kind = Kind(rawValue: bytes[0] >> 4) else { return nil }
            var value = UTPPacket(kind: kind, connectionID: short(2), timestamp: word(4), timestampDifference: word(8), window: word(12),
                                  sequence: short(16), acknowledgement: short(18))
            // Every link of the chain is at least 2 bytes long, so this ends.
            var next = bytes[1]
            var position = Self.headerLength
            while next != 0 {
                guard position + 2 <= bytes.count else { return nil }
                let (kind, length) = (next, Int(bytes[position + 1]))
                next = bytes[position]
                position += 2
                guard position + length <= bytes.count else { return nil }
                if kind == Self.selectiveAckExtension {
                    guard length >= 4, length % 4 == 0, value.selectiveAck == nil else { return nil }
                    value.selectiveAck = Data(bytes[position..<(position + length)])
                }
                position += length
            }
            return (value, position)
        }
        guard let (value, start) = parsed else { return nil }
        self = value
        payload = Data(packet.dropFirst(start))
        guard kind != .data || !payload.isEmpty else { return nil }
    }

    var encoded: Data {
        var data = Data(capacity: Self.headerLength + 2 + (selectiveAck?.count ?? 0) + payload.count)
        func append(_ value: some FixedWidthInteger) { withUnsafeBytes(of: value.bigEndian) { data.append(contentsOf: $0) } }
        append(kind.rawValue << 4 | Self.version)
        append(selectiveAck == nil ? 0 : Self.selectiveAckExtension)
        append(connectionID)
        append(timestamp)
        append(timestampDifference)
        append(window)
        append(sequence)
        append(acknowledgement)
        if let selectiveAck {
            append(UInt8(0))
            append(UInt8(truncatingIfNeeded: selectiveAck.count))
            data.append(selectiveAck)
        }
        data.append(payload)
        return data
    }

    /// The packets a bit field names.
    static func sequences(in bits: Data, after acknowledgement: UInt16) -> [UInt16] {
        var result: [UInt16] = []
        for (index, byte) in bits.enumerated() where byte != 0 {
            for bit in 0..<8 where byte & (1 << UInt8(bit)) != 0 {
                result.append(acknowledgement &+ 2 &+ UInt16(truncatingIfNeeded: index * 8 + bit))
            }
        }
        return result
    }

    /// The other way round. nil when nothing lies within reach.
    static func selectiveAck(for sequences: some Sequence<UInt16>, after acknowledgement: UInt16) -> Data? {
        var bytes = [UInt8](repeating: 0, count: maximumSelectiveAck)
        var highest = -1
        for sequence in sequences {
            let bit = Int(sequence &- acknowledgement &- 2)
            guard bit < maximumSelectiveAck * 8 else { continue }
            bytes[bit / 8] |= 1 << UInt8(bit % 8)
            highest = max(highest, bit)
        }
        guard highest >= 0 else { return nil }
        return Data(bytes.prefix((highest / 32 + 1) * 4))
    }
}

extension UInt16 {
    /// Signed distance on the circle of sequence numbers: positive when `self` comes after `other`.
    func distance(after other: UInt16) -> Int { Int(Int16(bitPattern: self &- other)) }
}
