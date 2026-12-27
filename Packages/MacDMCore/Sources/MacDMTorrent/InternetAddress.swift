import Foundation

/// This Mac's own address on the IPv6 internet.
enum InternetAddress {
    /// The one that connections to the internet come from, which is a temporary one where the system
    /// uses those. nil without IPv6. Nothing is sent: `connect` on a UDP socket only picks the route.
    static func ipv6() -> PeerAddress? {
        let descriptor = socket(AF_INET6, SOCK_DGRAM, 0)
        guard descriptor >= 0 else { return nil }
        defer { close(descriptor) }
        // Some address of the internet; 2001:db8::/32 may have no route.
        var target = sockaddr_in6()
        target.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
        target.sin6_family = sa_family_t(AF_INET6)
        target.sin6_port = UInt16(9).bigEndian
        withUnsafeMutableBytes(of: &target.sin6_addr) { $0.copyBytes(from: [0x20, 0x00] + [UInt8](repeating: 0, count: 13) + [1]) }
        var length = socklen_t(MemoryLayout<sockaddr_in6>.size)
        let isRouted = withUnsafeMutablePointer(to: &target) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(descriptor, $0, length) == 0 && getsockname(descriptor, $0, &length) == 0 }
        }
        guard isRouted, let address = withUnsafeBytes(of: target.sin6_addr, { PeerAddress(ip: Array($0), port: 0) }), address.isGlobalIPv6 else { return nil }
        return address
    }
}

extension PeerAddress {
    /// In 2000::/3, the part of IPv6 that is given out to networks on the internet.
    var isGlobalIPv6: Bool { isIPv6 && (ip.first ?? 0) & 0xE0 == 0x20 }
}
