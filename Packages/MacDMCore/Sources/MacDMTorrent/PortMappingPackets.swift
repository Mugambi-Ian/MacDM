import Foundation

/// What a mapping forwards.
enum MappedProtocol: Sendable, CaseIterable {
    case tcp, udp

    /// IP protocol number, used by PCP.
    var number: UInt8 { self == .tcp ? 6 : 17 }
    /// NAT-PMP.
    var opcode: UInt8 { self == .tcp ? 2 : 1 }
    /// UPnP.
    var name: String { self == .tcp ? "TCP" : "UDP" }
}

private func bytes(_ value: some FixedWidthInteger) -> Data { withUnsafeBytes(of: value.bigEndian) { Data($0) } }

/// Reads big-endian numbers. The caller checks the length first.
private func number<T: FixedWidthInteger>(_ data: [UInt8], _ offset: Int, _ type: T.Type) -> T {
    data[offset..<(offset + MemoryLayout<T>.size)].reduce(0) { $0 << 8 | T(truncatingIfNeeded: $1) }
}

/// Port Control Protocol (RFC 6887), the MAP operation.
enum PCP {
    struct Mapping: Sendable, Equatable {
        var externalPort: UInt16
        /// 4 bytes. nil when the router gave none.
        var externalAddress: Data?
        var lifetime: UInt32
    }

    enum Answer: Sendable, Equatable {
        case mapped(Mapping)
        case refused(code: UInt8)
        /// The router speaks only the older NAT-PMP.
        case tooNew
    }

    private static let mappedPrefix = Data(count: 10) + Data([0xFF, 0xFF])

    /// `lifetime` 0 removes the mapping.
    static func request(_ kind: MappedProtocol, port: UInt16, suggested: UInt16, suggestedAddress: Data?, lifetime: UInt32, client: Data, nonce: Data) -> Data {
        var packet = Data([2, 1, 0, 0]) + bytes(lifetime) + mappedPrefix + client
        packet += nonce + Data([kind.number, 0, 0, 0]) + bytes(port) + bytes(suggested)
        return packet + mappedPrefix + (suggestedAddress ?? Data(count: 4))
    }

    /// nil when the packet is not an answer to this request.
    static func answer(_ packet: Data, _ kind: MappedProtocol, port: UInt16, nonce: Data) -> Answer? {
        let data = [UInt8](packet)
        // A NAT-PMP router answers a request of another version with "unsupported version".
        if data.count >= 8, data[0] == 0, data[1] & 0x80 != 0, number(data, 2, UInt16.self) == 1 { return .tooNew }
        guard data.count >= 24, data.count <= 1_100, data[0] == 2 else { return nil }
        guard data[1] == 0x81 else { return nil }
        // An error about the version may come without the rest.
        if data[3] == 1 { return .tooNew }
        guard data.count >= 60, Data(data[24..<36]) == nonce, data[36] == kind.number, number(data, 40, UInt16.self) == port else { return nil }
        guard data[3] == 0 else { return .refused(code: data[3]) }
        let external = number(data, 42, UInt16.self)
        let address = Data(data[44..<60])
        let ip = address.prefix(12) == mappedPrefix && address.suffix(4) != Data(count: 4) ? Data(address.suffix(4)) : nil
        return .mapped(Mapping(externalPort: external, externalAddress: ip, lifetime: number(data, 4, UInt32.self)))
    }

    static func reason(_ code: UInt8) -> String {
        switch code {
        case 2: "not authorised"
        case 4: "not supported"
        case 7: "network failure"
        case 8: "no resources left"
        case 10: "too many forwarded ports"
        case 11: "the external port is not available"
        default: "error \(code)"
        }
    }
}

/// NAT Port Mapping Protocol (RFC 6886).
enum NATPMP {
    enum Answer: Sendable, Equatable {
        case address(Data)
        case mapped(externalPort: UInt16, lifetime: UInt32)
        case refused(code: UInt16)
    }

    static let addressRequest = Data([0, 0])

    /// `lifetime` 0 removes the mapping; the external port must be 0 then.
    static func request(_ kind: MappedProtocol, port: UInt16, suggested: UInt16, lifetime: UInt32) -> Data {
        Data([0, kind.opcode, 0, 0]) + bytes(port) + bytes(suggested) + bytes(lifetime)
    }

    /// nil when the packet is not an answer to this request.
    static func addressAnswer(_ packet: Data) -> Answer? {
        let data = [UInt8](packet)
        guard data.count >= 4, data[0] == 0, data[1] == 128 else { return nil }
        let code = number(data, 2, UInt16.self)
        guard code == 0 else { return .refused(code: code) }
        return data.count >= 12 ? .address(Data(data[8..<12])) : nil
    }

    static func mapAnswer(_ packet: Data, _ kind: MappedProtocol, port: UInt16) -> Answer? {
        let data = [UInt8](packet)
        guard data.count >= 4, data[0] == 0, data[1] == 128 + kind.opcode else { return nil }
        let code = number(data, 2, UInt16.self)
        guard code == 0 else { return .refused(code: code) }
        guard data.count >= 16, number(data, 8, UInt16.self) == port else { return nil }
        return .mapped(externalPort: number(data, 10, UInt16.self), lifetime: number(data, 12, UInt32.self))
    }

    static func reason(_ code: UInt16) -> String {
        switch code {
        case 2: "not authorised"
        case 3: "network failure"
        case 4: "no resources left"
        default: "error \(code)"
        }
    }
}
