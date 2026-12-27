import Foundation
import Synchronization

/// Runs `Tools/utp/utp.py`, the independent implementation of uTP.
public final class UTPReference: Sendable {
    public struct Failure: Error {}

    /// What the script saw of one connection.
    public struct Facts: Decodable, Sendable {
        /// What the other side sent against the rules.
        public var violations: [String]
        public var resent: Int
        public var selectiveAcksSeen: Int
        public var selectiveAcksSent: Int
        public var largestPacket: Int
        public var received: Int
        public var sha1: String
        public var reset: Bool
        public var ended: Bool
        /// `connect` got back what it had sent.
        public var matches: Bool
    }

    private static func process(_ arguments: [String]) -> Process {
        var root = URL(filePath: #filePath)
        for _ in 0..<5 { root.deleteLastPathComponent() }
        let process = Process()
        process.executableURL = URL(filePath: "/usr/bin/python3")
        process.arguments = [root.appending(path: "Tools/utp/utp.py").path(percentEncoded: false)] + arguments
        return process
    }

    /// Feeds lines to `packets` or `parse` and returns the lines that come out.
    public static func run(_ command: String, _ lines: [String]) async throws -> [String] {
        let folder = try TemporaryDirectory()
        let (input, output) = (folder.url.appending(path: "in"), folder.url.appending(path: "out"))
        try Data(lines.joined(separator: "\n").utf8).write(to: input)
        try Data().write(to: output)
        let process = process([command])
        process.standardInput = try FileHandle(forReadingFrom: input)
        process.standardOutput = try FileHandle(forWritingTo: output)
        let status: Int32 = try await withCheckedThrowingContinuation { continuation in
            process.terminationHandler = { continuation.resume(returning: $0.terminationStatus) }
            do { try process.run() } catch {
                process.terminationHandler = nil
                continuation.resume(throwing: error)
            }
        }
        guard status == 0 else { throw Failure() }
        return try String(contentsOf: output, encoding: .utf8).split(separator: "\n").map(String.init)
    }

    private let process: Process
    private let input = Pipe()
    private let lines: AsyncStream<String>

    /// `listen` or `connect`, with the options listed at the top of the script.
    public init(_ command: String, _ options: [String] = []) throws {
        process = Self.process([command, "--exit-with-stdin"] + options)
        let output = Pipe()
        process.standardInput = input
        process.standardOutput = output
        let (lines, continuation) = AsyncStream<String>.makeStream()
        self.lines = lines
        let partial = Mutex(Data())
        output.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            guard !data.isEmpty else {
                handle.readabilityHandler = nil
                return continuation.finish()
            }
            partial.withLock { partial in
                partial += data
                while let end = partial.firstIndex(of: UInt8(ascii: "\n")) {
                    continuation.yield(String(decoding: partial[..<end], as: UTF8.self))
                    partial = Data(partial[partial.index(after: end)...])
                }
            }
        }
        try process.run()
    }

    private func line() async throws -> Data {
        for await line in lines { return Data(line.utf8) }
        throw Failure()
    }

    /// Where `listen` waits. Call once, before `facts`.
    public func port() async throws -> UInt16 {
        guard let port = try JSONDecoder().decode([String: UInt16].self, from: try await line())["port"] else { throw Failure() }
        return port
    }

    /// Waits until the connection is over.
    public func facts() async throws -> Facts {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        return try decoder.decode(Facts.self, from: try await line())
    }

    deinit { if process.isRunning { process.terminate() } }
}

/// A network between UDP ports on this Mac that loses, repeats, delays, and reorders packets, and
/// has firewalls. Each host that joins gets a public port; hosts know each other only by those.
///
/// What happens to the n-th packet from one host to another depends only on the seed, not on timing.
public final class DatagramShim: Sendable {
    public struct Faults: Sendable {
        /// Shares of all packets, 0 to 1.
        public var loss: Double
        public var duplication: Double
        /// These arrive a few milliseconds later than those behind them.
        public var reordering: Double
        public var delay: Duration
        public init(loss: Double = 0, duplication: Double = 0, reordering: Double = 0, delay: Duration = .zero) {
            self.loss = loss
            self.duplication = duplication
            self.reordering = reordering
            self.delay = delay
        }
    }

    public struct Counts: Sendable {
        public var forwarded = 0
        public var lost = 0
        public var duplicated = 0
        public var reordered = 0
        /// Stopped by a firewall.
        public var blocked = 0
    }

    private struct Host {
        var descriptor: Int32
        var publicPort: UInt16
        var isFirewalled: Bool
        /// Public ports it has sent something to. A firewall lets those answer.
        var contacted: Set<UInt16> = []
        /// Packets to each other host.
        var sent: [UInt16: UInt64] = [:]
    }

    private struct State {
        /// By the real port.
        var hosts: [UInt16: Host] = [:]
        var sources: [any DispatchSourceRead] = []
        var counts = Counts()
    }

    private let queue = DispatchQueue(label: "local.macdm.tests.datagram-shim")
    private let seed: UInt64
    private let faults: Faults
    private let state = Mutex(State())
    public var counts: Counts { state.withLock { $0.counts } }

    public init(seed: UInt64 = 1, _ faults: Faults = Faults()) {
        self.seed = seed
        self.faults = faults
    }

    deinit { for source in state.withLock({ $0.sources }) { source.cancel() } }

    /// `isFirewalled`: only hosts it has written to can reach it. Returns its public port. Hosts that
    /// have not joined do so with their first packet, without a firewall.
    public func join(_ port: UInt16, isFirewalled: Bool = false) throws -> UInt16 {
        let descriptor = socket(AF_INET, SOCK_DGRAM, 0)
        guard descriptor >= 0 else { throw POSIXError(.EMFILE) }
        _ = fcntl(descriptor, F_SETFL, O_NONBLOCK)
        var size: Int32 = 1 << 20
        setsockopt(descriptor, SOL_SOCKET, SO_RCVBUF, &size, socklen_t(MemoryLayout<Int32>.size))
        var address = Self.address(0)
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let isBound = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(descriptor, $0, length) == 0 && getsockname(descriptor, $0, &length) == 0 }
        }
        guard isBound else {
            close(descriptor)
            throw POSIXError(.EADDRNOTAVAIL)
        }
        let publicPort = UInt16(bigEndian: address.sin_port)
        let source = DispatchSource.makeReadSource(fileDescriptor: descriptor, queue: queue)
        source.setEventHandler { [weak self] in self?.receive(descriptor, for: port) }
        source.setCancelHandler { close(descriptor) }
        state.withLock { state in
            state.hosts[port] = Host(descriptor: descriptor, publicPort: publicPort, isFirewalled: isFirewalled)
            state.sources.append(source)
        }
        source.activate()
        return publicPort
    }

    private static func address(_ port: UInt16) -> sockaddr_in {
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = port.bigEndian
        address.sin_addr.s_addr = UInt32(0x7F00_0001).bigEndian
        return address
    }

    private func receive(_ descriptor: Int32, for receiver: UInt16) {
        for _ in 0..<256 {
            var address = sockaddr_in()
            var length = socklen_t(MemoryLayout<sockaddr_in>.size)
            var packet = [UInt8](repeating: 0, count: 4_096)
            let count = packet.withUnsafeMutableBytes { bytes in
                withUnsafeMutablePointer(to: &address) {
                    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { recvfrom(descriptor, bytes.baseAddress, bytes.count, 0, $0, &length) }
                }
            }
            guard count >= 0 else { return }
            pass(Array(packet.prefix(count)), from: UInt16(bigEndian: address.sin_port), to: receiver)
        }
    }

    private func pass(_ packet: [UInt8], from sender: UInt16, to receiver: UInt16) {
        if state.withLock({ $0.hosts[sender] == nil }) { _ = try? join(sender) }
        let deliveries: (Int32, [Duration])? = state.withLock { state in
            guard var source = state.hosts[sender], let target = state.hosts[receiver] else { return nil }
            source.contacted.insert(target.publicPort)
            let number = source.sent[receiver, default: 0]
            source.sent[receiver] = number + 1
            state.hosts[sender] = source
            guard !target.isFirewalled || target.contacted.contains(source.publicPort) else {
                state.counts.blocked += 1
                return nil
            }
            // Ports differ from run to run, so only which host joined first tells the directions apart.
            var random = Generator(state: seed &+ number &* 0x9E37_79B9 &+ (source.descriptor < target.descriptor ? 1 << 40 : 0))
            guard Double.random(in: 0..<1, using: &random) >= faults.loss else {
                state.counts.lost += 1
                return nil
            }
            var delays = [faults.delay]
            if Double.random(in: 0..<1, using: &random) < faults.reordering {
                state.counts.reordered += 1
                delays[0] += .microseconds(Int.random(in: 1_000...4_000, using: &random))
            }
            if Double.random(in: 0..<1, using: &random) < faults.duplication {
                state.counts.duplicated += 1
                delays.append(faults.delay + .microseconds(Int.random(in: 0...2_000, using: &random)))
            }
            state.counts.forwarded += delays.count
            return (source.descriptor, delays)
        }
        guard let (descriptor, delays) = deliveries else { return }
        for delay in delays {
            guard delay > .zero else {
                Self.send(packet, descriptor, receiver)
                continue
            }
            let microseconds = delay.components.seconds * 1_000_000 + delay.components.attoseconds / 1_000_000_000_000
            // Holds the shim, so that the socket is still open.
            queue.asyncAfter(deadline: .now() + .microseconds(Int(microseconds))) { [self] in withExtendedLifetime(self) { Self.send(packet, descriptor, receiver) } }
        }
    }

    private static func send(_ packet: [UInt8], _ descriptor: Int32, _ port: UInt16) {
        var target = address(port)
        withUnsafePointer(to: &target) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { _ = sendto(descriptor, packet, packet.count, 0, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
    }

    private struct Generator: RandomNumberGenerator {
        var state: UInt64
        mutating func next() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ z >> 30) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ z >> 27) &* 0x94D0_49BB_1331_11EB
            return z ^ z >> 31
        }
    }
}
