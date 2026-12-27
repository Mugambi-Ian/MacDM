import Foundation
import Network

/// BEP 15: connect, then announce, over a short-lived socket of its own.
actor UDPTracker {
    static let maximumTries = 4
    private static let connectionLifetime = Duration.seconds(60)

    private let time: TimeSource
    private let policy: NetworkPolicy
    /// Connection ids by `host:port`.
    private var connections: [String: (id: Data, expires: Duration)] = [:]

    init(time: TimeSource, policy: NetworkPolicy) {
        self.time = time
        self.policy = policy
    }

    func announce(_ request: AnnounceRequest, host: String, port: UInt16) async throws -> AnnounceResponse {
        try await ask(host, port, { Self.announcePacket(request, $0, $1) }) { try Self.parseAnnounce($0, isIPv6: $1) }
    }

    func scrape(_ hashes: [Digest20], host: String, port: UInt16) async throws -> ScrapeResponse {
        try await ask(host, port, { Self.scrapePacket(hashes, $0, $1) }) { packet, _ in try Self.parseScrape(packet, hashes) }
    }

    /// `make` gets the connection id and the transaction id; `parse` the packet and whether it came over IPv6.
    private func ask<Answer: Sendable>(_ host: String, _ port: UInt16, _ make: @escaping @Sendable (Data, UInt32) -> Data,
                                       _ parse: (Data, Bool) throws -> Answer) async throws -> Answer {
        guard let port = NWEndpoint.Port(rawValue: port) else { throw TrackerError("The tracker's address has no port.") }
        let key = "\(host):\(port.rawValue)"
        guard policy.allowsDatagrams() else { throw TrackerError("UDP trackers are not used with a proxy.") }
        policy.observe(.datagramSocket)
        let exchange = UDPExchange(host: NWEndpoint.Host(host), port: port, policy: policy, time: time)
        defer { exchange.close() }

        for attempt in 0..<Self.maximumTries {
            let timeout = Duration.seconds(15 << attempt)
            if connections[key].map({ $0.expires <= time.now() }) ?? true {
                connections[key] = nil
                guard let answer = try await exchange.request(timeout: timeout, { Self.connectPacket($0) }) else { continue }
                let id = try Self.parseConnect(answer.packet)
                connections[key] = (id, time.now() + Self.connectionLifetime)
            }
            guard let connection = connections[key]?.id else { continue }
            guard let answer = try await exchange.request(timeout: timeout, { @Sendable in make(connection, $0) }) else { continue }
            do {
                return try parse(answer.packet, answer.isIPv6)
            } catch {
                // The tracker may have forgotten the id; get a new one next time.
                connections[key] = nil
                throw error
            }
        }
        throw TrackerError("The tracker did not answer in time.")
    }

    // MARK: Packets

    static func connectPacket(_ transaction: UInt32) -> Data {
        var packet = Data([0, 0, 0x04, 0x17, 0x27, 0x10, 0x19, 0x80])
        packet.append(bigEndian: 0)
        packet.append(bigEndian: Int(transaction))
        return packet
    }

    static func announcePacket(_ request: AnnounceRequest, _ connection: Data, _ transaction: UInt32) -> Data {
        var packet = connection
        packet.append(bigEndian: 1)
        packet.append(bigEndian: Int(transaction))
        packet.append(request.infoHash.bytes)
        packet.append(request.peerID.bytes)
        for count in [request.downloaded, request.left, request.uploaded] {
            packet.append(bigEndian: Int(count >> 32 & 0xFFFF_FFFF))
            packet.append(bigEndian: Int(count & 0xFFFF_FFFF))
        }
        packet.append(bigEndian: Int(request.event.rawValue))
        packet.append(bigEndian: 0)  // Our address: whatever the packet came from.
        packet.append(bigEndian: Int(request.key))
        packet.append(bigEndian: request.wanted)
        packet.append(contentsOf: [UInt8(request.port >> 8), UInt8(request.port & 0xFF)])
        return packet
    }

    /// Checks the action. The transaction id has been checked by the exchange.
    static func body(_ packet: Data, action: Int, minimum: Int) throws(TrackerError) -> Data {
        guard packet.count >= 8 else { throw TrackerError("The tracker sent an invalid response.") }
        if packet.bigEndian(at: 0) == 3 { throw TrackerError(fromTracker: String(decoding: packet.dropFirst(8), as: UTF8.self)) }
        guard packet.bigEndian(at: 0) == action, packet.count >= minimum else { throw TrackerError("The tracker sent an invalid response.") }
        return Data(packet.dropFirst(8))
    }

    static func parseConnect(_ packet: Data) throws(TrackerError) -> Data { Data(try body(packet, action: 0, minimum: 16).prefix(8)) }

    static func parseAnnounce(_ packet: Data, isIPv6: Bool) throws(TrackerError) -> AnnounceResponse {
        let body = try body(packet, action: 1, minimum: 20)
        return AnnounceResponse(interval: Int64(body.bigEndian(at: 0)), minimumInterval: nil,
                                peers: PeerAddress.compact(Data(body.dropFirst(12)), isIPv6: isIPv6, limit: AnnounceResponse.maximumPeers),
                                seeds: body.bigEndian(at: 8), leechers: body.bigEndian(at: 4))
    }
}

/// One UDP socket to one tracker, and at most one question at a time.
private actor UDPExchange: QueueActor {
    nonisolated let queue = DispatchSerialQueue(label: "local.macdm.torrent.udp-tracker")
    nonisolated var unownedExecutor: UnownedSerialExecutor { queue.asUnownedSerialExecutor() }

    typealias Answer = (packet: Data, isIPv6: Bool)

    private let connection: NWConnection
    private let policy: NetworkPolicy
    private let time: TimeSource
    private var waiting: (transaction: UInt32, continuation: CheckedContinuation<Answer?, any Error>)?
    private var isStarted = false

    init(host: NWEndpoint.Host, port: NWEndpoint.Port, policy: NetworkPolicy, time: TimeSource) {
        self.policy = policy
        let parameters = NWParameters.udp
        // A proxy of the system carries none.
        parameters.preferNoProxies = true
        if policy.loopbackOnly { parameters.requiredInterfaceType = .loopback }
        connection = NWConnection(host: host, port: port, using: parameters)
        self.time = time
    }

    nonisolated func close() { connection.cancel() }

    /// nil after `timeout` without a matching answer.
    func request(timeout: Duration, _ make: @Sendable (UInt32) -> Data) async throws -> Answer? {
        // The setting may have changed since the last packet.
        guard policy.allowsDatagrams() else { throw TrackerError("UDP trackers are not used with a proxy.") }
        policy.observe(.datagram)
        if !isStarted {
            isStarted = true
            connection.start(queue: queue)
            receive()
        }
        let transaction = UInt32.random(in: .min ... .max)
        let packet = make(transaction)
        let timer = Task {
            // Also when the clock is cancelled: `finish` ignores what is no longer waiting.
            try? await time.sleep(timeout)
            finish(transaction, .success(nil))
        }
        defer { timer.cancel() }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                guard !Task.isCancelled else { return continuation.resume(throwing: CancellationError()) }
                waiting = (transaction, continuation)
                connection.send(content: packet, completion: .idempotent)
            }
        } onCancel: {
            post { $0.finish(transaction, .failure(CancellationError())) }
        }
    }

    private func finish(_ transaction: UInt32, _ result: Result<Answer?, any Error>) {
        guard let waiting, waiting.transaction == transaction else { return }
        self.waiting = nil
        waiting.continuation.resume(with: result)
    }

    private func receive() {
        connection.receiveMessage { [weak self] data, _, _, error in
            self?.post { exchange in
                if let data, data.count >= 8 {
                    // Anything that does not carry the id we just made up is not an answer to us.
                    exchange.finish(UInt32(data.bigEndian(at: 4)), .success((data, exchange.isIPv6)))
                }
                // A refused port reports an error for each packet; the time limit deals with it.
                if case .cancelled = exchange.connection.state { return }
                if case .failed = exchange.connection.state { return }
                if error == nil { exchange.receive() }
            }
        }
    }

    private var isIPv6: Bool { PeerAddress(connection.currentPath?.remoteEndpoint)?.isIPv6 ?? false }
}
