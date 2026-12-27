import Foundation

/// What this client offers in the handshake. Later features add their bit here.
struct PeerCapabilities: OptionSet, Sendable {
    let rawValue: Int
    /// BEP 10.
    static let extensionProtocol = PeerCapabilities(rawValue: 1 << 0)
    /// BEP 5.
    static let dht = PeerCapabilities(rawValue: 1 << 1)
    /// BEP 6.
    static let fast = PeerCapabilities(rawValue: 1 << 2)
    /// BEP 52. Offered where the version 2 info-hash is known.
    static let version2 = PeerCapabilities(rawValue: 1 << 3)

    /// Byte and mask in the reserved bytes.
    private static let bits: [(PeerCapabilities, Int, UInt8)] =
        [(.extensionProtocol, 5, 0x10), (.dht, 7, 0x01), (.fast, 7, 0x04), (.version2, 7, 0x10)]

    var reserved: Data {
        var bytes = Data(repeating: 0, count: 8)
        for (capability, index, mask) in Self.bits where contains(capability) { bytes[index] |= mask }
        return bytes
    }

    init(rawValue: Int) { self.rawValue = rawValue }

    init(reserved: Data) {
        let bytes = [UInt8](reserved)
        self = []
        for (capability, index, mask) in Self.bits where index < bytes.count && bytes[index] & mask != 0 { insert(capability) }
    }
}

struct PeerHandshake: Sendable, Equatable {
    static let length = 68
    static let prefixLength = 20
    private static let prefix = Data([19]) + Data("BitTorrent protocol".utf8)

    var capabilities: PeerCapabilities
    var infoHash: Digest20
    var peerID: PeerID

    var encoded: Data { Self.prefix + capabilities.reserved + infoHash.bytes + peerID.bytes }

    init(capabilities: PeerCapabilities, infoHash: Digest20, peerID: PeerID) {
        self.capabilities = capabilities
        self.infoHash = infoHash
        self.peerID = peerID
    }

    init?(_ data: Data) {
        let bytes = [UInt8](data)
        guard bytes.count == Self.length, Self.isPrefix(data), let hash = Digest20(bytes[28..<48]),
              let id = PeerID(bytes[48..<68])
        else { return nil }
        self.init(capabilities: PeerCapabilities(reserved: Data(bytes[20..<28])), infoHash: hash, peerID: id)
    }

    /// Whether `data`, possibly incomplete, can be the start of a handshake.
    static func isPrefix(_ data: Data) -> Bool { data.prefix(prefix.count).elementsEqual(prefix.prefix(data.count)) }
}

enum PeerMessage: Sendable, Equatable {
    case keepAlive, choke, unchoke, interested, notInterested
    case have(Int)
    case bitfield(Data)
    case request(BlockRequest)
    case piece(index: Int, offset: Int, data: Data)
    case cancel(BlockRequest)
    case port(UInt16)
    case extended(id: UInt8, payload: Data)
    // BEP 6.
    case suggest(Int)
    case haveAll, haveNone
    case reject(BlockRequest)
    case allowedFast(Int)
    // BEP 52. The hashes of `hashes` come last: first the requested ones, then the uncles.
    case hashRequest(HashRequest)
    case hashes(HashRequest, Data)
    case hashReject(HashRequest)
    /// Ignored.
    case unknown(UInt8)

    var encoded: Data {
        var body = Data()
        switch self {
        case .keepAlive: return Data(repeating: 0, count: 4)
        case .choke: body = Data([0])
        case .unchoke: body = Data([1])
        case .interested: body = Data([2])
        case .notInterested: body = Data([3])
        case .haveAll: body = Data([14])
        case .haveNone: body = Data([15])
        case .have(let index): body = Self.pieceBody(4, index)
        case .suggest(let index): body = Self.pieceBody(13, index)
        case .allowedFast(let index): body = Self.pieceBody(17, index)
        case .bitfield(let bits):
            body.append(5)
            body.append(bits)
        case .request(let block): body = Self.blockBody(6, block)
        case .cancel(let block): body = Self.blockBody(8, block)
        case .reject(let block): body = Self.blockBody(16, block)
        case .piece(let index, let offset, let data):
            body.reserveCapacity(9 + data.count)
            body.append(7)
            body.append(bigEndian: index)
            body.append(bigEndian: offset)
            body.append(data)
        case .port(let port):
            body = Data([9, UInt8(port >> 8), UInt8(port & 0xFF)])
        case .extended(let id, let payload):
            body = Data([20, id])
            body.append(payload)
        case .hashRequest(let request): body = Data([21]) + request.encoded
        case .hashes(let request, let hashes): body = Data([22]) + request.encoded + hashes
        case .hashReject(let request): body = Data([23]) + request.encoded
        case .unknown(let id): body = Data([id])
        }
        var frame = Data(capacity: 4 + body.count)
        frame.append(bigEndian: body.count)
        frame.append(body)
        return frame
    }

    private static func pieceBody(_ id: UInt8, _ piece: Int) -> Data {
        var body = Data([id])
        body.append(bigEndian: piece)
        return body
    }

    private static func blockBody(_ id: UInt8, _ block: BlockRequest) -> Data {
        var body = pieceBody(id, block.piece)
        body.append(bigEndian: block.offset)
        body.append(bigEndian: block.length)
        return body
    }
}

extension Data {
    /// 32 bits. The value must fit.
    mutating func append(bigEndian value: Int) {
        let word = UInt32(value)
        append(contentsOf: [UInt8(word >> 24), UInt8(word >> 16 & 0xFF), UInt8(word >> 8 & 0xFF), UInt8(word & 0xFF)])
    }

    /// 32 bits at `offset` from the start. The caller has checked the length.
    func bigEndian(at offset: Int) -> Int {
        let start = startIndex + offset
        return Int(self[start]) << 24 | Int(self[start + 1]) << 16 | Int(self[start + 2]) << 8 | Int(self[start + 3])
    }
}

enum PeerProtocolError: Error, Equatable {
    case oversized(id: UInt8, length: Int)
    case malformed(id: UInt8, length: Int)
}

/// Cuts the byte stream after the handshake into messages. Refuses a frame as soon as its length is
/// known to be wrong, so it never holds more than one legal frame and one read.
struct PeerMessageParser {
    /// Longest allowed frame, including its 4 byte length.
    static let maximumPieceFrame = PieceGeometry.blockSize + 13
    static let maximumLargeFrame = 1024 * 1024
    static let maximumSmallFrame = 64
    static let maximumHashesFrame = 5 + HashRequest.encodedLength + 32 * HashRequest.maximumHashes

    private var buffer = Data()

    var bufferedBytes: Int { buffer.count }

    mutating func append(_ data: Data) { buffer.append(data) }

    /// Every complete message. After an error the connection must be dropped.
    mutating func messages() throws(PeerProtocolError) -> [PeerMessage] {
        var result: [PeerMessage] = []
        var position = 0
        while let (message, length) = try next(at: position) {
            result.append(message)
            position += length
        }
        // A fresh copy, so that the messages' slices and the rest do not keep each other alive.
        if position > 0 { buffer = Data(buffer.dropFirst(position)) }
        return result
    }

    private func next(at position: Int) throws(PeerProtocolError) -> (PeerMessage, Int)? {
        let available = buffer.count - position
        guard available >= 4 else { return nil }
        let length = buffer.bigEndian(at: position)
        guard length > 0 else { return (.keepAlive, 4) }
        guard length <= Self.maximumLargeFrame - 4 else { throw .oversized(id: .max, length: length) }
        guard available >= 5 else { return nil }
        let id = buffer[buffer.startIndex + position + 4]
        let limit = switch id {
        case 7: Self.maximumPieceFrame
        case 5, 20: Self.maximumLargeFrame
        case 22: Self.maximumHashesFrame
        default: Self.maximumSmallFrame
        }
        guard length + 4 <= limit else { throw .oversized(id: id, length: length) }
        guard available >= 4 + length else { return nil }
        let start = buffer.startIndex + position + 5
        let payload = buffer[start..<(start + length - 1)]
        return (try Self.decode(id, payload), 4 + length)
    }

    private static func decode(_ id: UInt8, _ payload: Data) throws(PeerProtocolError) -> PeerMessage {
        func require(_ condition: Bool) throws(PeerProtocolError) {
            guard condition else { throw .malformed(id: id, length: payload.count) }
        }
        func block() -> BlockRequest {
            BlockRequest(piece: payload.bigEndian(at: 0), offset: payload.bigEndian(at: 4), length: payload.bigEndian(at: 8))
        }
        switch id {
        case 0...3:
            try require(payload.isEmpty)
            return [.choke, .unchoke, .interested, .notInterested][Int(id)]
        case 14, 15:
            try require(payload.isEmpty)
            return id == 14 ? .haveAll : .haveNone
        case 4, 13, 17:
            try require(payload.count == 4)
            let piece = payload.bigEndian(at: 0)
            return id == 4 ? .have(piece) : id == 13 ? .suggest(piece) : .allowedFast(piece)
        case 5: return .bitfield(Data(payload))
        case 6, 8, 16:
            try require(payload.count == 12)
            return id == 6 ? .request(block()) : id == 8 ? .cancel(block()) : .reject(block())
        case 7:
            try require(payload.count > 8)
            return .piece(index: payload.bigEndian(at: 0), offset: payload.bigEndian(at: 4), data: Data(payload.dropFirst(8)))
        case 9:
            try require(payload.count == 2)
            return .port(UInt16(payload[payload.startIndex]) << 8 | UInt16(payload[payload.startIndex + 1]))
        case 20:
            try require(!payload.isEmpty)
            return .extended(id: payload[payload.startIndex], payload: Data(payload.dropFirst()))
        case 21, 23:
            guard let request = HashRequest(payload) else { throw .malformed(id: id, length: payload.count) }
            return id == 21 ? .hashRequest(request) : .hashReject(request)
        case 22:
            guard let request = HashRequest(payload.prefix(HashRequest.encodedLength)) else { throw .malformed(id: id, length: payload.count) }
            return .hashes(request, Data(payload.dropFirst(HashRequest.encodedLength)))
        default: return .unknown(id)
        }
    }
}
