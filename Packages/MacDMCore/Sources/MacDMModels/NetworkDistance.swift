import Foundation
import Network

extension URL {
    /// Whether this address is on the local network or this Mac while `origin` is farther away. What a
    /// server chooses unasked, such as a redirect, must not lead there: it would let a stranger send
    /// requests to services that only the owner's own network can reach.
    public func isNearer(than origin: URL) -> Bool { NetworkDistance.of(self) < NetworkDistance.of(origin) }

    /// Whether this address is on this Mac or the local network, by the same reading.
    public var isNearby: Bool { NetworkDistance.of(self) < 2 }
}

private enum NetworkDistance {
    /// 0: this Mac. 1: the local network. 2: anywhere else. A name is not looked up, except the ones
    /// that always mean this Mac or the local network.
    static func of(_ url: URL) -> Int {
        var host = (url.host(percentEncoded: false) ?? "").lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "[]."))
        if let zone = host.firstIndex(of: "%") { host = String(host[..<zone]) }
        if host.isEmpty || host == "localhost" || host.hasSuffix(".localhost") { return 0 }
        if host.hasSuffix(".local") { return 1 }
        // `127.1` and `2130706433` are this Mac too. A leading zero means octal to some and nothing to
        // the resolver of macOS, so the nearer of the two readings counts.
        var four = in_addr()
        let readings = [inet_aton(host, &four) == 1 ? withUnsafeBytes(of: &four) { Array($0) } : nil,
                        IPv4Address(host).map { Array($0.rawValue) }]
        if let nearest = readings.compactMap({ $0.map(of) }).min() { return nearest }
        var six = in6_addr()
        guard inet_pton(AF_INET6, host, &six) == 1 else { return 2 }
        let bytes = withUnsafeBytes(of: &six) { Array($0) }
        // IPv4 in IPv6: mapped, translated (NAT64), or in the old compatible form, which `::` and `::1` have too.
        if bytes[0..<10].allSatisfy({ $0 == 0 }), [[0, 0], [0xFF, 0xFF]].contains(Array(bytes[10..<12])) {
            return bytes[0..<15].allSatisfy { $0 == 0 } ? 0 : of(Array(bytes[12...]))
        }
        if bytes[0..<12].elementsEqual([0, 0x64, 0xFF, 0x9B, 0, 0, 0, 0, 0, 0, 0, 0]) { return of(Array(bytes[12...])) }
        return bytes[0] & 0xFE == 0xFC || (bytes[0] == 0xFE && bytes[1] & 0xC0 == 0x80) ? 1 : 2
    }

    private static func of(_ four: [UInt8]) -> Int {
        switch (four[0], four[1]) {
        case (0, _), (127, _): 0
        case (10, _), (172, 16...31), (192, 168), (169, 254), (100, 64...127): 1
        default: 2
        }
    }
}
