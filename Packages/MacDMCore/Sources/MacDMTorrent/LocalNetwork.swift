import Foundation

/// The default router and this Mac's place on its network. IPv4 only.
struct Router: Sendable, Equatable {
    /// 4 bytes each.
    var address: Data
    var localAddress: Data
    var netmask: Data

    /// On the same subnet, in a range that is never routed on the internet, and not this Mac.
    func isLocalDevice(_ ip: Data) -> Bool {
        ip != localAddress && Self.isPrivate(ip) && Self.sameSubnet(ip, localAddress, netmask)
    }

    /// RFC 1918 and link-local.
    static func isPrivate(_ ip: Data) -> Bool {
        let bytes = [UInt8](ip)
        guard bytes.count == 4 else { return false }
        return switch bytes[0] {
        case 10: true
        case 172: (16...31).contains(bytes[1])
        case 192: bytes[1] == 168
        case 169: bytes[1] == 254
        default: false
        }
    }

    static func sameSubnet(_ a: Data, _ b: Data, _ mask: Data) -> Bool {
        a.count == 4 && b.count == 4 && mask.count == 4 && mask.first != 0 && zip(zip(a, b), mask).allSatisfy { ($0.0 ^ $0.1) & $1 == 0 }
    }

    /// From the system's own tables, never from the network (spec/13 section 16.2). nil without a
    /// router, and when it is not on a private network: there is nothing to forward then.
    static func current() -> Router? {
        for route in RoutingTable.read() where route.isDefault {
            guard let gateway = route.gateway else { continue }
            for (address, mask) in RoutingTable.addresses(ofInterface: route.interface) {
                let router = Router(address: gateway, localAddress: address, netmask: mask)
                if router.isLocalDevice(gateway) { return router }
            }
        }
        return nil
    }
}

enum RoutingTable {
    struct Route: Sendable, Equatable {
        /// 4 bytes; a missing mask means a route to one host.
        var destination: Data
        var mask: Data?
        /// nil when the route leads to an interface and not to a router.
        var gateway: Data?
        var interface: UInt32
        var flags: Int32

        /// The one in use. Those of further interfaces are marked as scoped to them.
        var isDefault: Bool {
            flags & RTF_UP != 0 && flags & RTF_GATEWAY != 0 && flags & RTF_IFSCOPE == 0
                && destination == Data(count: 4) && mask == Data(count: 4)
        }
    }

    static func read() -> [Route] {
        var name: [Int32] = [CTL_NET, PF_ROUTE, 0, AF_INET, NET_RT_DUMP, 0]
        // The table can grow between the two calls.
        for _ in 0..<3 {
            var size = 0
            guard sysctl(&name, UInt32(name.count), nil, &size, nil, 0) == 0, size > 0 else { return [] }
            size += size / 4
            var buffer = [UInt8](repeating: 0, count: size)
            if sysctl(&name, UInt32(name.count), &buffer, &size, nil, 0) == 0 { return routes(buffer.prefix(size)) }
            guard errno == ENOMEM else { return [] }
        }
        return []
    }

    /// A dump is a row of `rt_msghdr`, each followed by socket addresses in the order of the bits
    /// in `rtm_addrs`.
    static func routes(_ dump: some Collection<UInt8>) -> [Route] {
        let bytes = [UInt8](dump)
        var routes: [Route] = []
        var start = 0
        while start + MemoryLayout<rt_msghdr>.size <= bytes.count {
            let header = bytes.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: start, as: rt_msghdr.self) }
            let end = start + Int(header.rtm_msglen)
            guard Int(header.rtm_msglen) >= MemoryLayout<rt_msghdr>.size, end <= bytes.count else { break }
            if Int32(header.rtm_version) == RTM_VERSION {
                var addresses: [Int32: ArraySlice<UInt8>] = [:]
                var position = start + MemoryLayout<rt_msghdr>.size
                for bit in 0..<Int32(8) where header.rtm_addrs & (1 << bit) != 0 {
                    guard position < end else { break }
                    let length = Int(bytes[position])
                    guard position + length <= end else { break }
                    addresses[1 << bit] = bytes[position..<(position + length)]
                    // Rounded up to 4; an empty address takes 4 as well.
                    position += max(4, (length + 3) & ~3)
                }
                if let destination = addresses[RTA_DST].flatMap({ ipv4($0) }) {
                    routes.append(Route(destination: destination, mask: addresses[RTA_NETMASK].map(mask), gateway: addresses[RTA_GATEWAY].flatMap { ipv4($0) },
                                        interface: UInt32(header.rtm_index), flags: header.rtm_flags))
                }
            }
            start = end
        }
        return routes
    }

    /// Length, family, port (2), address (4).
    private static func ipv4(_ address: ArraySlice<UInt8>) -> Data? {
        guard address.count >= 8, address[address.startIndex + 1] == UInt8(AF_INET) else { return nil }
        return Data(address.dropFirst(4).prefix(4))
    }

    /// Cut off after its last byte that is not 0, and without a family.
    private static func mask(_ address: ArraySlice<UInt8>) -> Data {
        let bytes = Data(address.dropFirst(4).prefix(4))
        return bytes + Data(count: 4 - bytes.count)
    }

    static func addresses(ofInterface index: UInt32) -> [(address: Data, mask: Data)] {
        var first: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&first) == 0 else { return [] }
        defer { freeifaddrs(first) }
        // Masks are cut here too.
        func bytes(_ address: UnsafeMutablePointer<sockaddr>?) -> Data? {
            address.map { mask([UInt8](UnsafeRawBufferPointer(start: $0, count: Int($0.pointee.sa_len)))[...]) }
        }
        var result: [(Data, Data)] = []
        for entry in sequence(first: first, next: { $0?.pointee.ifa_next }).compactMap({ $0?.pointee }) {
            guard entry.ifa_addr?.pointee.sa_family == sa_family_t(AF_INET), if_nametoindex(entry.ifa_name) == index,
                  let address = bytes(entry.ifa_addr), let mask = bytes(entry.ifa_netmask)
            else { continue }
            result.append((address, mask))
        }
        return result
    }
}

/// Where port forwarding looks for the router. Everything it sends goes to addresses from here.
struct ForwardingNetwork: Sendable {
    var router: @Sendable () -> Router?
    /// NAT-PMP and PCP.
    var mappingPort: UInt16
    /// Where UPnP searches go.
    var searchAddress: PeerAddress
    /// Whether a device that answered a search may be spoken to.
    var isLocalDevice: @Sendable (_ ip: Data, _ router: Router) -> Bool
    /// Refuses to send anything to another machine, whatever the rest says.
    var isLoopbackOnly: Bool

    static let live = ForwardingNetwork(
        router: Router.current, mappingPort: 5351, searchAddress: PeerAddress(ip: [239, 255, 255, 250], port: 1900)!,
        isLocalDevice: { $1.isLocalDevice($0) }, isLoopbackOnly: false)

    /// For tests: a router and a UPnP device played on this Mac.
    static func loopback(mappingPort: UInt16, searchPort: UInt16) -> ForwardingNetwork {
        let this = Data([127, 0, 0, 1])
        return ForwardingNetwork(
            router: { Router(address: this, localAddress: this, netmask: Data([255, 0, 0, 0])) }, mappingPort: mappingPort,
            searchAddress: PeerAddress(ip: this, port: searchPort)!, isLocalDevice: { ip, _ in ip.first == 127 }, isLoopbackOnly: true)
    }

    func maySend(to ip: Data) -> Bool { !isLoopbackOnly || ip.first == 127 }
}
