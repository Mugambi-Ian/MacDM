import Foundation
import Synchronization

/// Takes packets that arrive on the torrent port: the DHT and uTP.
protocol DatagramHandler: AnyObject, Sendable {
    /// Whether this packet belongs to the handler, judged by its first bytes. Called on the socket's queue.
    func accepts(_ packet: Data) -> Bool
    func receive(_ packet: Data, from address: PeerAddress)
}

/// Owns the UDP socket on the torrent port and hands packets to the handlers, first match first.
/// Opened when the first handler registers.
actor UDPPort: QueueActor {
    nonisolated let queue = DispatchSerialQueue(label: "local.macdm.torrent.udp")
    nonisolated var unownedExecutor: UnownedSerialExecutor { queue.asUnownedSerialExecutor() }

    private let policy: NetworkPolicy
    private var descriptor: Int32 = -1
    private var source: (any DispatchSourceRead)?
    private var handlers: [any DatagramHandler] = []
    private(set) var port: UInt16? { didSet { current.withLock { $0 = port } } }
    private let current = Mutex<UInt16?>(nil)
    /// The same, for those who cannot wait.
    nonisolated var openPort: UInt16? { current.withLock { $0 } }

    init(policy: NetworkPolicy) { self.policy = policy }

    /// Opens the socket if needed. `port` 0 picks a free one. Throws a `POSIXError`.
    @discardableResult
    func register(_ handler: any DatagramHandler, port wanted: UInt16) throws -> UInt16 {
        let opened = try port ?? open(wanted)
        if !handlers.contains(where: { $0 === handler }) { handlers.append(handler) }
        return opened
    }

    /// Moves the socket to another port; the handlers stay. When this throws, the socket is closed
    /// and `register` opens it again.
    @discardableResult
    func rebind(_ wanted: UInt16) throws -> UInt16 {
        // Both users of the port move it when the setting changes; the second finds it done.
        if let port, wanted == port || wanted == 0 { return port }
        close()
        return try open(wanted)
    }

    /// Closes the socket after the last handler.
    func unregister(_ handler: any DatagramHandler) {
        handlers.removeAll { $0 === handler }
        if handlers.isEmpty { close() }
    }

    /// False when the address is not allowed or the packet could not be sent.
    @discardableResult
    func send(_ packet: Data, to address: PeerAddress) -> Bool {
        guard descriptor >= 0, policy.allowsPeer(address) else { return false }
        return packet.withUnsafeBytes { bytes in
            if policy.loopbackOnly {
                guard !address.isIPv6 else { return false }
                var target = sockaddr_in()
                target.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
                target.sin_family = sa_family_t(AF_INET)
                target.sin_port = address.port.bigEndian
                withUnsafeMutableBytes(of: &target.sin_addr) { $0.copyBytes(from: address.ip) }
                return Self.send(descriptor, bytes, &target)
            }
            var target = sockaddr_in6()
            target.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
            target.sin6_family = sa_family_t(AF_INET6)
            target.sin6_port = address.port.bigEndian
            let ip = address.isIPv6 ? address.ip : Data(repeating: 0, count: 10) + Data([0xFF, 0xFF]) + address.ip
            withUnsafeMutableBytes(of: &target.sin6_addr) { $0.copyBytes(from: ip) }
            return Self.send(descriptor, bytes, &target)
        }
    }

    private static func send<Address>(_ descriptor: Int32, _ bytes: UnsafeRawBufferPointer, _ target: inout Address) -> Bool {
        withUnsafeBytes(of: &target) { raw in
            guard let address = raw.baseAddress?.assumingMemoryBound(to: sockaddr.self) else { return false }
            return sendto(descriptor, bytes.baseAddress, bytes.count, 0, address, socklen_t(raw.count)) == bytes.count
        }
    }

    /// One socket for IPv4 and IPv6; on loopback only, IPv4 alone.
    private func open(_ wanted: UInt16) throws -> UInt16 {
        let family = policy.loopbackOnly ? AF_INET : AF_INET6
        let socket = Darwin.socket(family, SOCK_DGRAM, 0)
        guard socket >= 0 else { throw Self.failure() }
        var isOpen = false
        defer { if !isOpen { Darwin.close(socket) } }
        guard fcntl(socket, F_SETFL, O_NONBLOCK) == 0, fcntl(socket, F_SETFD, FD_CLOEXEC) == 0 else { throw Self.failure() }

        let bound: Int32
        if policy.loopbackOnly {
            var address = sockaddr_in()
            address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            address.sin_family = sa_family_t(AF_INET)
            address.sin_port = wanted.bigEndian
            address.sin_addr.s_addr = UInt32(0x7F00_0001).bigEndian
            bound = withUnsafePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(socket, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
            }
        } else {
            var off: Int32 = 0
            guard setsockopt(socket, IPPROTO_IPV6, IPV6_V6ONLY, &off, socklen_t(MemoryLayout<Int32>.size)) == 0 else { throw Self.failure() }
            var address = sockaddr_in6()
            address.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
            address.sin6_family = sa_family_t(AF_INET6)
            address.sin6_port = wanted.bigEndian
            bound = withUnsafePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(socket, $0, socklen_t(MemoryLayout<sockaddr_in6>.size)) }
            }
        }
        guard bound == 0 else { throw Self.failure() }

        var storage = sockaddr_storage()
        var length = socklen_t(MemoryLayout<sockaddr_storage>.size)
        let named = withUnsafeMutablePointer(to: &storage) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(socket, $0, &length) }
        }
        guard named == 0, let local = Self.address(storage) else { throw Self.failure() }

        let source = DispatchSource.makeReadSource(fileDescriptor: socket, queue: queue)
        source.setEventHandler { [weak self] in self?.assumeIsolated { $0.drain() } }
        source.setCancelHandler { Darwin.close(socket) }
        source.activate()
        isOpen = true
        descriptor = socket
        self.source = source
        port = local.port
        return local.port
    }

    private func close() {
        source?.cancel()
        source = nil
        descriptor = -1
        port = nil
    }

    private func drain() {
        // Bounded, so that a flood cannot keep this queue from anything else.
        for _ in 0..<256 {
            var storage = sockaddr_storage()
            var length = socklen_t(MemoryLayout<sockaddr_storage>.size)
            var packet = Data(count: 2_048)
            let count = packet.withUnsafeMutableBytes { buffer in
                withUnsafeMutablePointer(to: &storage) {
                    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                        recvfrom(descriptor, buffer.baseAddress, buffer.count, 0, $0, &length)
                    }
                }
            }
            guard count >= 0 else { return }
            guard count > 0, let address = Self.address(storage), policy.allowsPeer(address) else { continue }
            packet.count = count
            handlers.first { $0.accepts(packet) }?.receive(packet, from: address)
        }
    }

    private static func address(_ storage: sockaddr_storage) -> PeerAddress? {
        withUnsafeBytes(of: storage) { raw in
            switch Int32(storage.ss_family) {
            case AF_INET:
                let address = raw.loadUnaligned(as: sockaddr_in.self)
                return withUnsafeBytes(of: address.sin_addr) { PeerAddress(ip: Array($0), port: UInt16(bigEndian: address.sin_port)) }
            case AF_INET6:
                let address = raw.loadUnaligned(as: sockaddr_in6.self)
                return withUnsafeBytes(of: address.sin6_addr) { PeerAddress(ip: Array($0), port: UInt16(bigEndian: address.sin6_port)) }
            default: return nil
            }
        }
    }

    private static func failure() -> POSIXError { POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
}
