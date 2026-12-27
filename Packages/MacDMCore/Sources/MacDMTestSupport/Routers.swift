import Foundation
import Network
import Synchronization

// Routers for tests of port forwarding (spec/13 section 16), played on 127.0.0.1. They read and
// write packets and documents by themselves, not with the code under test.

/// A UDP socket on 127.0.0.1 that answers every packet.
private final class DatagramServer: Sendable {
    let port: UInt16
    private let source: any DispatchSourceRead

    init(_ answer: @escaping @Sendable (Data) -> [Data]) throws {
        let descriptor = socket(AF_INET, SOCK_DGRAM, 0)
        guard descriptor >= 0 else { throw POSIXError(.EMFILE) }
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = UInt32(0x7F00_0001).bigEndian
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let isBound = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(descriptor, $0, length) == 0 && getsockname(descriptor, $0, &length) == 0 }
        }
        guard isBound else {
            Darwin.close(descriptor)
            throw POSIXError(.EADDRNOTAVAIL)
        }
        port = UInt16(bigEndian: address.sin_port)
        source = DispatchSource.makeReadSource(fileDescriptor: descriptor, queue: DispatchQueue(label: "local.macdm.tests.datagrams"))
        source.setEventHandler {
            var sender = sockaddr_storage()
            var length = socklen_t(MemoryLayout<sockaddr_storage>.size)
            var packet = Data(count: 2_048)
            withUnsafeMutablePointer(to: &sender) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { sender in
                    let count = packet.withUnsafeMutableBytes { recvfrom(descriptor, $0.baseAddress, $0.count, 0, sender, &length) }
                    guard count >= 0 else { return }
                    for reply in answer(Data(packet.prefix(count))) {
                        _ = reply.withUnsafeBytes { sendto(descriptor, $0.baseAddress, $0.count, 0, sender, length) }
                    }
                }
            }
        }
        source.setCancelHandler { Darwin.close(descriptor) }
        source.activate()
    }

    deinit { source.cancel() }
}

/// A router that speaks PCP, NAT-PMP, both, or neither.
public final class ScriptedGateway: Sendable {
    public struct Request: Sendable, Equatable {
        public enum Kind: Sendable { case pcp, natPMPAddress, natPMP }
        public var kind: Kind
        /// `tcp` or `udp`; empty for the address request.
        public var transport = ""
        public var port: UInt16 = 0
        public var suggested: UInt16 = 0
        public var lifetime: UInt32 = 0
        /// PCP only.
        public var nonce = Data()
        public var client = Data()
        public var suggestedAddress = Data()
    }

    public struct Behaviour: Sendable {
        public var speaksPCP = true
        public var speaksNATPMP = true
        /// Neither answers what it does not speak nor says so.
        public var isSilent = false
        /// Packets not answered at the start.
        public var ignored = 0
        /// nil: as asked for.
        public var externalPort: UInt16?
        public var externalAddress: [UInt8] = [198, 51, 100, 7]
        public var lifetime: UInt32 = 7_200
        /// Result code for mapping requests, 0 for success.
        public var refusal: UInt8 = 0
        /// Sent before each true answer.
        public var noise: [Data] = []
        public init() {}
    }

    private struct State {
        var behaviour: Behaviour
        var requests: [Request] = []
        var mappings: [String: UInt16] = [:]
    }

    private final class Router: Sendable {
        let state: Mutex<State>
        init(_ behaviour: Behaviour) { state = Mutex(State(behaviour: behaviour)) }
    }

    private let router: Router
    private let server: DatagramServer
    public var port: UInt16 { server.port }

    public init(_ configure: (inout Behaviour) -> Void = { _ in }) throws {
        var behaviour = Behaviour()
        configure(&behaviour)
        let router = Router(behaviour)
        self.router = router
        server = try DatagramServer { packet in router.state.withLock { Self.answer(packet, &$0) } }
    }

    /// Everything asked, repetitions included.
    public var requests: [Request] { router.state.withLock { $0.requests } }
    /// `tcp 51413` to the external port.
    public var mappings: [String: UInt16] { router.state.withLock { $0.mappings } }
    public func change(_ body: @Sendable (inout Behaviour) -> Void) { router.state.withLock { body(&$0.behaviour) } }
    public func forgetEverything() {
        router.state.withLock { state in
            state.requests = []
            state.mappings = [:]
        }
    }

    private static func number(_ bytes: [UInt8], _ range: Range<Int>) -> UInt32 { bytes[range].reduce(0) { $0 << 8 | UInt32($1) } }
    private static func big(_ value: some FixedWidthInteger) -> [UInt8] { withUnsafeBytes(of: value.bigEndian) { Array($0) } }

    private static func answer(_ packet: Data, _ state: inout State) -> [Data] {
        let bytes = [UInt8](packet)
        guard bytes.count >= 2 else { return [] }
        let behaviour = state.behaviour
        var request: Request
        switch (bytes[0], bytes[1], bytes.count) {
        case (0, 0, 2): request = Request(kind: .natPMPAddress)
        case (0, 1...2, 12):
            request = Request(kind: .natPMP, transport: bytes[1] == 2 ? "tcp" : "udp", port: UInt16(number(bytes, 4..<6)),
                              suggested: UInt16(number(bytes, 6..<8)), lifetime: number(bytes, 8..<12))
        case (2, 1, 60):
            request = Request(kind: .pcp, transport: bytes[36] == 6 ? "tcp" : bytes[36] == 17 ? "udp" : "?", port: UInt16(number(bytes, 40..<42)),
                              suggested: UInt16(number(bytes, 42..<44)), lifetime: number(bytes, 4..<8), nonce: Data(bytes[24..<36]),
                              client: Data(bytes[8..<24]), suggestedAddress: Data(bytes[44..<60]))
        default: return []
        }
        state.requests.append(request)
        guard !behaviour.isSilent else { return [] }
        if state.behaviour.ignored > 0 {
            state.behaviour.ignored -= 1
            return []
        }
        let isPCP = request.kind == .pcp
        guard isPCP ? behaviour.speaksPCP : behaviour.speaksNATPMP else {
            // RFC 6886 section 3.5, and RFC 6887 section 9.
            if isPCP, behaviour.speaksNATPMP { return [Data([0, 128 + bytes[1], 0, 1] + big(UInt32(77)))] }
            if !isPCP, behaviour.speaksPCP { return [Data([2, 128 + bytes[1], 0, 1] + [UInt8](repeating: 0, count: 20))] }
            return []
        }
        if request.kind == .natPMPAddress { return behaviour.noise + [Data([0, 128, 0, 0] + big(UInt32(77)) + behaviour.externalAddress)] }

        let key = "\(request.transport) \(request.port)"
        var external = behaviour.externalPort ?? request.suggested
        if behaviour.refusal == 0 {
            if request.lifetime == 0 {
                external = 0
                state.mappings[key] = nil
            } else {
                state.mappings[key] = external
            }
        }
        let lifetime = request.lifetime == 0 ? 0 : behaviour.lifetime
        let reply: [UInt8]
        if isPCP {
            reply = [2, 0x81, 0, behaviour.refusal] + big(lifetime) + big(UInt32(77)) + [UInt8](repeating: 0, count: 12) + bytes[24..<36]
                + [bytes[36], 0, 0, 0] + big(request.port) + big(external) + [UInt8](repeating: 0, count: 10) + [0xFF, 0xFF] + behaviour.externalAddress
        } else {
            reply = [0, 128 + bytes[1], 0, behaviour.refusal] + big(UInt32(77)) + big(request.port) + big(external) + big(lifetime)
        }
        return behaviour.noise + [Data(reply)]
    }
}

/// A router that is found and controlled with UPnP.
public final class ScriptedUPnPRouter: Sendable {
    public struct Call: Sendable, Equatable {
        public var path: String
        public var action: String
        public var soapAction: String
        public var arguments: [String: String]
        /// Names in the order they came.
        public var order: [String]
    }

    public struct Behaviour: Sendable {
        /// Which device type answers a search. nil: none.
        public var deviceVersion: Int? = 1
        /// The LOCATION of the answer. nil: the real one.
        public var location: String?
        public var service = "urn:schemas-upnp-org:service:WANIPConnection:1"
        public var controlURL = "/ctl/IPConn"
        /// The whole description instead of the usual one.
        public var description: Data?
        public var descriptionStatus = "200 OK"
        /// Header lines for the description, such as a redirect.
        public var descriptionHeaders = ""
        public var usesChunks = false
        public var externalAddress = "203.0.113.9"
        /// The UPnP error for a call, or nil for success.
        public var fault: @Sendable (Call) -> Int? = { _ in nil }
        public init() {}
    }

    private struct State {
        var behaviour: Behaviour
        var httpPort: UInt16 = 0
        var searches: [String] = []
        var gets: [String] = []
        var calls: [Call] = []
        var mappings: [String: [String: String]] = [:]
    }

    private final class Router: Sendable {
        let state: Mutex<State>
        init(_ behaviour: Behaviour) { state = Mutex(State(behaviour: behaviour)) }
    }

    private static let queue = DispatchQueue(label: "local.macdm.tests.upnp")
    private let router: Router
    private let listener: NWListener
    private let search: DatagramServer
    /// Where searches must be sent.
    public var searchPort: UInt16 { search.port }
    public var httpPort: UInt16 { router.state.withLock { $0.httpPort } }
    public var searches: [String] { router.state.withLock { $0.searches } }
    /// Paths fetched.
    public var gets: [String] { router.state.withLock { $0.gets } }
    public var calls: [Call] { router.state.withLock { $0.calls } }
    /// `TCP 51413`, by external port, to the arguments of the call.
    public var mappings: [String: [String: String]] { router.state.withLock { $0.mappings } }
    public func change(_ body: @Sendable (inout Behaviour) -> Void) { router.state.withLock { body(&$0.behaviour) } }

    public static func start(_ configure: (inout Behaviour) -> Void = { _ in }) async throws -> ScriptedUPnPRouter {
        var behaviour = Behaviour()
        configure(&behaviour)
        let router = Router(behaviour)
        let parameters = NWParameters.tcp
        parameters.requiredInterfaceType = .loopback
        let listener = try NWListener(using: parameters)
        listener.newConnectionHandler = { connection in
            connection.start(queue: queue)
            read(connection, Data(), router)
        }
        let (states, continuation) = AsyncStream<NWListener.State>.makeStream()
        listener.stateUpdateHandler = { continuation.yield($0) }
        listener.start(queue: queue)
        for await state in states {
            if case .failed(let error) = state { throw error }
            guard case .ready = state, let port = listener.port?.rawValue else { continue }
            router.state.withLock { $0.httpPort = port }
            let search = try DatagramServer { packet in router.state.withLock { answerSearch(packet, &$0) } }
            return ScriptedUPnPRouter(router: router, listener: listener, search: search)
        }
        throw ScriptedPeer.Closed()
    }

    private init(router: Router, listener: NWListener, search: DatagramServer) {
        self.router = router
        self.listener = listener
        self.search = search
    }

    deinit { listener.cancel() }

    private static func answerSearch(_ packet: Data, _ state: inout State) -> [Data] {
        let text = String(decoding: packet, as: UTF8.self)
        state.searches.append(text)
        guard let version = state.behaviour.deviceVersion, text.hasPrefix("M-SEARCH * HTTP/1.1\r\n"), text.hasSuffix("\r\n\r\n"),
              text.contains("MAN: \"ssdp:discover\"\r\n")
        else { return [] }
        let type = "urn:schemas-upnp-org:device:InternetGatewayDevice:\(version)"
        guard text.contains("ST: \(type)\r\n") else { return [] }
        let location = state.behaviour.location ?? "http://127.0.0.1:\(state.httpPort)/desc.xml"
        return [Data("HTTP/1.1 200 OK\r\nCACHE-CONTROL: max-age=120\r\nST: \(type)\r\nUSN: uuid:test::\(type)\r\nEXT:\r\nLocation: \(location)\r\n\r\n".utf8)]
    }

    private static func read(_ connection: NWConnection, _ received: Data, _ router: Router) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { data, _, isComplete, error in
            let received = received + (data ?? Data())
            if let end = received.firstRange(of: Data("\r\n\r\n".utf8)) {
                let head = String(decoding: received[..<end.lowerBound], as: UTF8.self)
                let length = head.components(separatedBy: "\r\n").first { $0.lowercased().hasPrefix("content-length:") }
                    .flatMap { Int($0.dropFirst(15).trimmingCharacters(in: .whitespaces)) } ?? 0
                if received.endIndex - end.upperBound >= length {
                    let reply = router.state.withLock { answer(head, String(decoding: received[end.upperBound...], as: UTF8.self), &$0) }
                    connection.send(content: reply, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { _ in
                        // Held until the other side has gone, or the answer might not arrive.
                        connection.receive(minimumIncompleteLength: 1, maximumLength: 1) { _, _, _, _ in connection.cancel() }
                    })
                    return
                }
            }
            if isComplete || error != nil { connection.cancel() } else { read(connection, received, router) }
        }
    }

    private static func answer(_ head: String, _ body: String, _ state: inout State) -> Data {
        let lines = head.components(separatedBy: "\r\n")
        let request = lines[0].split(separator: " ").map(String.init)
        let behaviour = state.behaviour
        func reply(_ status: String, _ content: Data, _ headers: String = "") -> Data {
            guard behaviour.usesChunks else { return Data("HTTP/1.1 \(status)\r\n\(headers)Content-Length: \(content.count)\r\n\r\n".utf8) + content }
            let half = content.count / 2
            let parts = [content.prefix(half), content.dropFirst(half)].filter { !$0.isEmpty }
            return parts.reduce(Data("HTTP/1.1 \(status)\r\n\(headers)Transfer-Encoding: chunked\r\n\r\n".utf8)) {
                $0 + Data("\(String($1.count, radix: 16));x=y\r\n".utf8) + $1 + Data("\r\n".utf8)
            } + Data("0\r\n\r\n".utf8)
        }
        if request.first == "GET" {
            state.gets.append(request.count > 1 ? request[1] : "?")
            return reply(behaviour.descriptionStatus, behaviour.description ?? description(behaviour), behaviour.descriptionHeaders)
        }

        let soapAction = lines.first { $0.lowercased().hasPrefix("soapaction:") }?.dropFirst(11).trimmingCharacters(in: .whitespaces) ?? ""
        let action = body.firstMatch(of: /<u:(\w+) xmlns:u=/).map { String($0.1) } ?? "?"
        let pairs = body.matches(of: /<(New\w+)>([^<]*)<\/New\w+>/).map { (String($0.1), String($0.2)) }
        let call = Call(path: request.count > 1 ? request[1] : "?", action: action, soapAction: soapAction,
                        arguments: Dictionary(pairs, uniquingKeysWith: { $1 }), order: pairs.map(\.0))
        state.calls.append(call)
        func envelope(_ content: String) -> Data {
            Data("<?xml version=\"1.0\"?><s:Envelope xmlns:s=\"http://schemas.xmlsoap.org/soap/envelope/\"><s:Body>\(content)</s:Body></s:Envelope>".utf8)
        }
        if let code = behaviour.fault(call) {
            return reply("500 Internal Server Error", envelope("""
                <s:Fault><faultcode>s:Client</faultcode><faultstring>UPnPError</faultstring><detail>
                <UPnPError xmlns="urn:schemas-upnp-org:control-1-0"><errorCode>\(code)</errorCode><errorDescription>x</errorDescription></UPnPError>
                </detail></s:Fault>
                """))
        }
        let key = "\(call.arguments["NewProtocol"] ?? "?") \(call.arguments["NewExternalPort"] ?? "?")"
        var values = ""
        switch action {
        case "AddPortMapping": state.mappings[key] = call.arguments
        case "DeletePortMapping": state.mappings[key] = nil
        case "GetExternalIPAddress": values = "<NewExternalIPAddress>\(behaviour.externalAddress)</NewExternalIPAddress>"
        default: break
        }
        return reply("200 OK", envelope("<u:\(action)Response xmlns:u=\"\(behaviour.service)\">\(values)</u:\(action)Response>"))
    }

    /// As routers write it: the service sits three devices deep.
    private static func description(_ behaviour: Behaviour) -> Data {
        Data("""
            <?xml version="1.0"?>
            <root xmlns="urn:schemas-upnp-org:device-1-0"><specVersion><major>1</major><minor>0</minor></specVersion>
            <device><deviceType>urn:schemas-upnp-org:device:InternetGatewayDevice:1</deviceType><friendlyName>Router &amp; more</friendlyName>
            <serviceList><service><serviceType>urn:schemas-upnp-org:service:Layer3Forwarding:1</serviceType><controlURL>/ctl/L3F</controlURL></service></serviceList>
            <deviceList><device><deviceType>urn:schemas-upnp-org:device:WANDevice:1</deviceType>
            <deviceList><device><deviceType>urn:schemas-upnp-org:device:WANConnectionDevice:1</deviceType>
            <serviceList><service><serviceType>\(behaviour.service)</serviceType><serviceId>urn:upnp-org:serviceId:WANIPConn1</serviceId>
            <controlURL>\(behaviour.controlURL)</controlURL><eventSubURL>/evt</eventSubURL><SCPDURL>/scpd.xml</SCPDURL></service></serviceList>
            </device></deviceList></device></deviceList></device></root>
            """.utf8)
    }
}
