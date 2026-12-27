import Foundation

/// The multicast groups of BEP 14 on every network this Mac is in. macOS asks the owner for the
/// local-network permission when the first packet goes out (spec/13 section 16).
actor LiveMulticast: QueueActor, MulticastChannel {
    nonisolated let queue = DispatchSerialQueue(label: "local.macdm.torrent.multicast")
    nonisolated var unownedExecutor: UnownedSerialExecutor { queue.asUnownedSerialExecutor() }

    private let policy: NetworkPolicy
    private var sockets: [DHTFamily: (descriptor: Int32, source: any DispatchSourceRead)] = [:]
    private var networks: [LocalSubnet] = []
    private var receive: (@Sendable (Data, PeerAddress) -> Void)?

    /// nil where only this Mac may be reached: a multicast packet always leaves it.
    init?(policy: NetworkPolicy) {
        guard !policy.loopbackOnly else { return nil }
        self.policy = policy
    }

    nonisolated func open(_ receive: @escaping @Sendable (Data, PeerAddress) -> Void) { post { $0.opened(receive) } }
    nonisolated func close() { post { $0.closed() } }
    nonisolated func send(_ packet: Data, _ family: DHTFamily) { post { $0.sendNow(packet, family) } }

    private func opened(_ receive: @escaping @Sendable (Data, PeerAddress) -> Void) {
        closed()
        self.receive = receive
        networks = LocalSubnet.current()
        for family in DHTFamily.allCases { join(family) }
    }

    private func closed() {
        for socket in sockets.values { socket.source.cancel() }
        sockets = [:]
        receive = nil
    }

    private func interfaces(_ family: DHTFamily) -> Set<UInt32> { Set(networks.filter { $0.isIPv6 == (family == .ipv6) }.map(\.interface)) }

    /// Without this family only its half is missing, so failures are not reported.
    private func join(_ family: DHTFamily) {
        let interfaces = interfaces(family)
        guard !interfaces.isEmpty, policy.allowsDatagrams() else { return }
        policy.observe(.datagramSocket)
        let descriptor = socket(family == .ipv4 ? AF_INET : AF_INET6, SOCK_DGRAM, 0)
        guard descriptor >= 0 else { return }
        var isOpen = false
        defer { if !isOpen { Darwin.close(descriptor) } }
        func set(_ level: Int32, _ name: Int32, _ value: some Any) -> Bool {
            withUnsafeBytes(of: value) { setsockopt(descriptor, level, name, $0.baseAddress, socklen_t($0.count)) == 0 }
        }
        // Other clients on this Mac listen on the same port.
        guard fcntl(descriptor, F_SETFL, O_NONBLOCK) == 0, fcntl(descriptor, F_SETFD, FD_CLOEXEC) == 0,
              set(SOL_SOCKET, SO_REUSEADDR, Int32(1)), set(SOL_SOCKET, SO_REUSEPORT, Int32(1))
        else { return }
        let group = LocalAnnouncement.group(family)
        var joined = 0
        switch family {
        case .ipv4:
            guard set(IPPROTO_IP, IP_MULTICAST_TTL, UInt8(1)) else { return }
            var address = sockaddr_in()
            address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            address.sin_family = sa_family_t(AF_INET)
            address.sin_port = group.port.bigEndian
            guard Self.bind(descriptor, address) else { return }
            for index in interfaces {
                var request = ip_mreqn()
                withUnsafeMutableBytes(of: &request.imr_multiaddr) { $0.copyBytes(from: group.ip) }
                request.imr_ifindex = Int32(index)
                if set(IPPROTO_IP, IP_ADD_MEMBERSHIP, request) { joined += 1 }
            }
        case .ipv6:
            guard set(IPPROTO_IPV6, IPV6_V6ONLY, Int32(1)), set(IPPROTO_IPV6, IPV6_MULTICAST_HOPS, Int32(1)) else { return }
            var address = sockaddr_in6()
            address.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
            address.sin6_family = sa_family_t(AF_INET6)
            address.sin6_port = group.port.bigEndian
            guard Self.bind(descriptor, address) else { return }
            for index in interfaces {
                var request = ipv6_mreq()
                withUnsafeMutableBytes(of: &request.ipv6mr_multiaddr) { $0.copyBytes(from: group.ip) }
                request.ipv6mr_interface = index
                if set(IPPROTO_IPV6, IPV6_JOIN_GROUP, request) { joined += 1 }
            }
        }
        guard joined > 0 else { return }
        let source = DispatchSource.makeReadSource(fileDescriptor: descriptor, queue: queue)
        source.setEventHandler { [weak self] in self?.assumeIsolated { $0.drain(descriptor) } }
        source.setCancelHandler { Darwin.close(descriptor) }
        source.activate()
        isOpen = true
        sockets[family] = (descriptor, source)
    }

    private static func bind<Address>(_ descriptor: Int32, _ address: Address) -> Bool {
        withUnsafeBytes(of: address) { raw in
            raw.baseAddress.map { Darwin.bind(descriptor, $0.assumingMemoryBound(to: sockaddr.self), socklen_t(raw.count)) == 0 } ?? false
        }
    }

    private func sendNow(_ packet: Data, _ family: DHTFamily) {
        guard policy.allowsDatagrams(), let descriptor = sockets[family]?.descriptor else { return }
        policy.observe(.datagram)
        let group = LocalAnnouncement.group(family)
        for index in interfaces(family) {
            switch family {
            case .ipv4:
                var interface = ip_mreqn()
                interface.imr_ifindex = Int32(index)
                guard setsockopt(descriptor, IPPROTO_IP, IP_MULTICAST_IF, &interface, socklen_t(MemoryLayout<ip_mreqn>.size)) == 0 else { continue }
            case .ipv6:
                var interface = index
                guard setsockopt(descriptor, IPPROTO_IPV6, IPV6_MULTICAST_IF, &interface, socklen_t(MemoryLayout<UInt32>.size)) == 0 else { continue }
            }
            _ = UDPPort.send(descriptor, packet, to: group, asIPv6: family == .ipv6)
        }
    }

    private func drain(_ descriptor: Int32) {
        for _ in 0..<64 {
            guard let (packet, address) = UDPPort.receive(descriptor) else { return }
            // The port is open to everybody who can reach this Mac; only neighbours count.
            guard let packet, let address, networks.contains(where: { $0.contains(address) }) else { continue }
            receive?(packet, address)
        }
    }
}

/// An address of this Mac on a network that has multicast, and which part of it names the network.
struct LocalSubnet: Sendable, Equatable {
    var interface: UInt32
    var address: Data
    var mask: Data

    var isIPv6: Bool { address.count == 16 }

    func contains(_ other: PeerAddress) -> Bool {
        other.ip.count == address.count && mask.count == address.count
            && zip(zip(address, other.ip), mask).allSatisfy { ($0.0 ^ $0.1) & $1 == 0 }
    }

    /// Without tunnels, which are not local, and link-local IPv6, which cannot be connected to without
    /// naming the interface.
    static func current() -> [LocalSubnet] {
        var first: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&first) == 0 else { return [] }
        defer { freeifaddrs(first) }
        var result: [LocalSubnet] = []
        for entry in sequence(first: first, next: { $0?.pointee.ifa_next }).compactMap({ $0?.pointee }) {
            let flags = Int32(bitPattern: entry.ifa_flags)
            guard flags & (IFF_UP | IFF_MULTICAST) == IFF_UP | IFF_MULTICAST, flags & (IFF_LOOPBACK | IFF_POINTOPOINT) == 0,
                  let address = bytes(entry.ifa_addr), let mask = bytes(entry.ifa_netmask), mask.count == address.count,
                  !(address.count == 16 && address[0] == 0xFE && address[1] & 0xC0 == 0x80)
            else { continue }
            result.append(LocalSubnet(interface: if_nametoindex(entry.ifa_name), address: address, mask: mask))
        }
        return result
    }

    private static func bytes(_ pointer: UnsafeMutablePointer<sockaddr>?) -> Data? {
        guard let pointer else { return nil }
        let raw = UnsafeRawPointer(pointer)
        switch Int32(pointer.pointee.sa_family) {
        case AF_INET where Int(pointer.pointee.sa_len) >= MemoryLayout<sockaddr_in>.size:
            return withUnsafeBytes(of: raw.loadUnaligned(as: sockaddr_in.self).sin_addr) { Data($0) }
        case AF_INET6 where Int(pointer.pointee.sa_len) >= MemoryLayout<sockaddr_in6>.size:
            return withUnsafeBytes(of: raw.loadUnaligned(as: sockaddr_in6.self).sin6_addr) { Data($0) }
        default: return nil
        }
    }
}
