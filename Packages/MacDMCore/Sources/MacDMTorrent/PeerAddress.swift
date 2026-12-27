import Foundation
import Network

/// An IP address and port. IPv4 addresses mapped into IPv6 are stored as IPv4.
struct PeerAddress: Hashable, Sendable, CustomStringConvertible {
    /// 4 or 16 bytes.
    let ip: Data
    let port: UInt16

    init?(ip: some Collection<UInt8>, port: UInt16) {
        let bytes = Data(ip)
        let mappedPrefix = Data(repeating: 0, count: 10) + Data([0xFF, 0xFF])
        switch bytes.count {
        case 4: self.ip = bytes
        case 16: self.ip = bytes.prefix(12) == mappedPrefix ? Data(bytes.suffix(4)) : bytes
        default: return nil
        }
        self.port = port
    }

    /// An address literal, not a name.
    init?(host: String, port: UInt16) {
        if let v4 = IPv4Address(host) {
            self.init(ip: v4.rawValue, port: port)
        } else if let v6 = IPv6Address(host) {
            self.init(ip: v6.rawValue, port: port)
        } else {
            return nil
        }
    }

    /// What somebody typed: an address in full, not a name. nil also for what no peer can have; whether this
    /// Mac is allowed is for the network policy to say.
    init?(entered text: String, port: Int) {
        var host = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if host.hasPrefix("["), host.hasSuffix("]") { host = String(host.dropFirst().dropLast()) }
        guard let port = UInt16(exactly: port), port != 0, !host.contains("%"),
              host.contains(":") || host.split(separator: ".", omittingEmptySubsequences: false).count == 4,
              let address = PeerAddress(host: host, port: port), address.isLoopback || address.isUsablePeer
        else { return nil }
        self = address
    }

    /// `1.2.3.4:5` or `[::1]:5`.
    init?(_ text: String) {
        guard let colon = text.lastIndex(of: ":"), let port = UInt16(text[text.index(after: colon)...]) else { return nil }
        var host = text[..<colon]
        if host.hasPrefix("["), host.hasSuffix("]") {
            host = host.dropFirst().dropLast()
        } else if host.contains(":") {
            return nil
        }
        self.init(host: String(host), port: port)
    }

    init?(_ endpoint: NWEndpoint?) {
        guard case .hostPort(let host, let port)? = endpoint else { return nil }
        switch host {
        case .ipv4(let address): self.init(ip: address.rawValue, port: port.rawValue)
        case .ipv6(let address): self.init(ip: address.rawValue, port: port.rawValue)
        default: return nil
        }
    }

    /// Compact form (BEP 23, BEP 7): 6 or 18 bytes each. Port 0 is dropped.
    static func compact(_ data: Data, isIPv6: Bool, limit: Int) -> [PeerAddress] {
        let size = isIPv6 ? 18 : 6
        let bytes = [UInt8](data)
        return stride(from: 0, to: bytes.count - bytes.count % size, by: size).prefix(limit).compactMap { start in
            let port = UInt16(bytes[start + size - 2]) << 8 | UInt16(bytes[start + size - 1])
            return port == 0 ? nil : PeerAddress(ip: bytes[start..<(start + size - 2)], port: port)
        }
    }

    var isIPv6: Bool { ip.count == 16 }
    var hostText: String {
        isIPv6 ? (IPv6Address(ip).map { "\($0)" } ?? "?") : ip.map(String.init).joined(separator: ".")
    }
    var description: String { isIPv6 ? "[\(hostText)]:\(port)" : "\(hostText):\(port)" }

    var isLoopback: Bool { isIPv6 ? ip == Data(repeating: 0, count: 15) + Data([1]) : ip.first == 127 }

    /// Can belong to a peer at all: not unspecified, multicast, broadcast, or this Mac.
    var isUsablePeer: Bool {
        guard port != 0, !isLoopback, let first = ip.first else { return false }
        if isIPv6 { return first != 0xFF && ip.contains { $0 != 0 } }
        return first != 0 && first < 224
    }

    /// What a ban applies to: the host, except on this Mac, where many peers share one address.
    var banKey: PeerAddress { isLoopback ? self : PeerAddress(ip: ip, port: 0) ?? self }

    var endpoint: NWEndpoint? {
        guard let port = NWEndpoint.Port(rawValue: port) else { return nil }
        if isIPv6 { return IPv6Address(ip).map { .hostPort(host: .ipv6($0), port: port) } }
        return IPv4Address(ip).map { .hostPort(host: .ipv4($0), port: port) }
    }
}
