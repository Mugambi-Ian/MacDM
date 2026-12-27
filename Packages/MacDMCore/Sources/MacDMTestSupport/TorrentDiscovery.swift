import Foundation
import Network
import Synchronization

// Helpers for tests of the DHT and of peer extensions. Like `Torrents.swift`, with encoders of their own.

/// A UDP socket on loopback that keeps every packet it gets, and may answer.
public final class ScriptedNode: Sendable {
    public struct Packet: Sendable {
        public var data: Data
        /// On this Mac.
        public var port: UInt16
        public var text: String { String(decoding: data, as: UTF8.self) }
    }

    public let port: UInt16
    private let descriptor: Int32
    private let source: any DispatchSourceRead
    private let received = Mutex<[Packet]>([])

    public var packets: [Packet] { received.withLock { $0 } }

    /// `answer` makes the reply to a packet; nil: none.
    public init(answer: @escaping @Sendable (Packet) -> Data? = { _ in nil }) throws {
        let descriptor = socket(AF_INET, SOCK_DGRAM, 0)
        guard descriptor >= 0 else { throw POSIXError(.EMFILE) }
        var address = Self.address(0)
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let result = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(descriptor, $0, length) == 0 && getsockname(descriptor, $0, &length) == 0 }
        }
        guard result, fcntl(descriptor, F_SETFL, O_NONBLOCK) == 0 else {
            close(descriptor)
            throw POSIXError(.EADDRINUSE)
        }
        port = UInt16(bigEndian: address.sin_port)
        self.descriptor = descriptor
        source = DispatchSource.makeReadSource(fileDescriptor: descriptor, queue: DispatchQueue(label: "local.macdm.tests.scripted-node"))
        source.setEventHandler { [weak self] in self?.drain(answer) }
        source.setCancelHandler { close(descriptor) }
        source.activate()
    }

    deinit { source.cancel() }

    private static func address(_ port: UInt16) -> sockaddr_in {
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = port.bigEndian
        address.sin_addr.s_addr = UInt32(0x7F00_0001).bigEndian
        return address
    }

    private func drain(_ answer: (Packet) -> Data?) {
        while true {
            var buffer = [UInt8](repeating: 0, count: 65_536)
            var from = sockaddr_in()
            var length = socklen_t(MemoryLayout<sockaddr_in>.size)
            let count = withUnsafeMutablePointer(to: &from) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { recvfrom(descriptor, &buffer, buffer.count, 0, $0, &length) }
            }
            guard count >= 0 else { return }
            let packet = Packet(data: Data(buffer.prefix(count)), port: UInt16(bigEndian: from.sin_port))
            received.withLock { $0.append(packet) }
            if let reply = answer(packet) { send(reply, toPort: packet.port) }
        }
    }

    public func send(_ data: Data, toPort port: UInt16) {
        var target = Self.address(port)
        _ = data.withUnsafeBytes { bytes in
            withUnsafePointer(to: &target) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    sendto(descriptor, bytes.baseAddress, bytes.count, 0, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
        }
    }
}

/// A peer that knows only the extension protocol: it announces `ut_metadata` and `ut_pex`, and
/// answers requests for metadata as told. Listens on loopback.
public final class ScriptedMetadataPeer: Sendable {
    public enum Behaviour: Sendable {
        /// Sends these bytes, true or not.
        case serves(Data)
        case rejects
        case silent
        /// Answers with this payload whatever is asked.
        case says(Data)
    }

    /// The ids it wants to be sent the two extensions under.
    public static let metadataID: UInt8 = 7
    public static let exchangeID: UInt8 = 9

    private struct State {
        var requests: [Int] = []
        var connections: [ScriptedPeer] = []
        var closed = 0
        var exchanges: [Data] = []
        var handshakes: [Data] = []
    }

    public let port: UInt16
    private let listener: NWListener
    private let state: Shared

    private final class Shared: Sendable { let value = Mutex(State()) }

    /// Pieces asked for, in order.
    public var requests: [Int] { state.value.withLock { $0.requests } }
    public var connectionCount: Int { state.value.withLock { $0.connections.count } }
    public var closedCount: Int { state.value.withLock { $0.closed } }
    /// Bodies of the `ut_pex` messages received.
    public var exchanges: [Data] { state.value.withLock { $0.exchanges } }
    /// Bodies of the extension handshakes received.
    public var handshakes: [Data] { state.value.withLock { $0.handshakes } }

    /// Sends a raw frame to everybody connected.
    public func broadcast(_ frame: Data) async {
        for peer in state.value.withLock({ $0.connections }) { try? await peer.send(frame) }
    }

    /// `size` is what it says the metadata's size is; nil: the size of what it serves.
    public static func start(infoHash: Data, peerID: String, size: Int? = nil, _ behaviour: Behaviour) async throws -> ScriptedMetadataPeer {
        let parameters = NWParameters.tcp
        parameters.requiredInterfaceType = .loopback
        let listener = try NWListener(using: parameters)
        let state = Shared()
        listener.newConnectionHandler = { connection in
            let peer = ScriptedPeer(connection)
            Task {
                do { try await serve(peer, infoHash, peerID, size, behaviour, state) } catch is NotPlain { return peer.close() } catch {}
                state.value.withLock { $0.closed += 1 }
            }
        }
        let (states, continuation) = AsyncStream<NWListener.State>.makeStream()
        listener.stateUpdateHandler = { continuation.yield($0) }
        listener.start(queue: DispatchQueue(label: "local.macdm.tests.scripted-metadata"))
        for await next in states {
            if case .ready = next, let port = listener.port?.rawValue { return ScriptedMetadataPeer(port, listener, state) }
            if case .failed(let error) = next { throw error }
        }
        throw ScriptedPeer.Closed()
    }

    private init(_ port: UInt16, _ listener: NWListener, _ state: Shared) {
        (self.port, self.listener, self.state) = (port, listener, state)
    }

    deinit { listener.cancel() }

    public static func extensionHandshake(metadataSize: Int?, port: UInt16? = nil) -> Data {
        let size = metadataSize.map { "13:metadata_sizei\($0)e" } ?? ""
        return ScriptedPeer.frame(20, Data([0]) + Data("d1:md11:ut_metadatai\(metadataID)e6:ut_pexi\(exchangeID)ee\(size)\(port.map { "1:pi\($0)e" } ?? "")e".utf8))
    }

    private struct NotPlain: Error {}

    private static func serve(_ peer: ScriptedPeer, _ infoHash: Data, _ peerID: String, _ size: Int?, _ behaviour: Behaviour, _ state: Shared) async throws {
        // This peer knows no encryption: an encrypted attempt is dropped and does not count as a connection.
        guard try await peer.receive(exactly: 68).starts(with: [19] + Array("BitTorrent protocol".utf8)) else { throw NotPlain() }
        let content: Data? = if case .serves(let data) = behaviour { data } else { nil }
        try await peer.send(ScriptedPeer.handshake(infoHash: infoHash, peerID: peerID) + extensionHandshake(metadataSize: size ?? content?.count))
        state.value.withLock { $0.connections.append(peer) }
        var theirID: UInt8?
        while true {
            guard let message = try await peer.receiveMessage(), message.id == 20, let id = message.payload.first else { continue }
            let body = Data(message.payload.dropFirst())
            let text = String(decoding: body, as: UTF8.self)
            if id == 0 {
                state.value.withLock { $0.handshakes.append(body) }
                theirID = number(after: "11:ut_metadatai", in: text).flatMap { UInt8(exactly: $0) }
            } else if id == exchangeID {
                state.value.withLock { $0.exchanges.append(body) }
            } else if id == metadataID, text.contains("8:msg_typei0e"), let piece = number(after: "5:piecei", in: text), let theirID {
                state.value.withLock { $0.requests.append(piece) }
                let answer: Data?
                switch behaviour {
                case .silent: answer = nil
                case .rejects: answer = Data("d8:msg_typei2e5:piecei\(piece)ee".utf8)
                case .says(let data): answer = data
                case .serves(let data):
                    let part = data.dropFirst(piece * 16_384).prefix(16_384)
                    answer = Data("d8:msg_typei1e5:piecei\(piece)e10:total_sizei\(data.count)ee".utf8) + part
                }
                if let answer { try await peer.send(ScriptedPeer.frame(20, Data([theirID]) + answer)) }
            }
        }
    }

    private static func number(after key: String, in text: String) -> Int? {
        text.range(of: key).flatMap { Int(text[$0.upperBound...].prefix { $0.isNumber }) }
    }
}
