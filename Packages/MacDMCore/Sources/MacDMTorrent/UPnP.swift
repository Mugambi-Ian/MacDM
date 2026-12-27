import Foundation

// UPnP Internet Gateway Device (spec/13 section 16.4). Everything a device says is untrusted.

/// Searching for devices (SSDP).
enum SSDP {
    static let deviceTypes = [1, 2].map { "urn:schemas-upnp-org:device:InternetGatewayDevice:\($0)" }

    static func search(_ type: String) -> Data {
        Data("M-SEARCH * HTTP/1.1\r\nHOST: 239.255.255.250:1900\r\nMAN: \"ssdp:discover\"\r\nMX: 2\r\nST: \(type)\r\n\r\n".utf8)
    }

    /// Where the description of the router that sent this answer is. nil when it is not such an
    /// answer, or names any other machine than the sender.
    static func location(_ packet: Data, from sender: Data) -> DeviceURL? {
        guard packet.count <= 2_048 else { return nil }
        let lines = String(decoding: packet, as: UTF8.self).components(separatedBy: "\r\n")
        let first = lines[0].split(separator: " ")
        guard first.count >= 2, first[0].hasPrefix("HTTP/1."), first[1] == "200" else { return nil }
        var fields: [String: String] = [:]
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { continue }
            fields[line[..<colon].lowercased()] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }
        guard let type = fields["st"], deviceTypes.contains(type), let location = fields["location"] else { return nil }
        return DeviceURL(location, on: sender)
    }
}

/// A socket for searches. IPv4, bound to this Mac's address on the router's network, so that
/// nothing leaves through another interface.
final class SearchSocket: Sendable {
    /// Ends when the socket is closed.
    let answers: AsyncStream<(packet: Data, sender: Data)>
    private let descriptor: Int32
    private let source: any DispatchSourceRead
    private let network: ForwardingNetwork

    init?(from local: Data, in network: ForwardingNetwork) {
        let descriptor = socket(AF_INET, SOCK_DGRAM, 0)
        guard descriptor >= 0 else { return nil }
        var address = Self.address(local, port: 0)
        var interface = address.sin_addr
        // Two hops at most, as the standard asks.
        var hops: UInt8 = 2
        let isReady = fcntl(descriptor, F_SETFL, O_NONBLOCK) == 0 && fcntl(descriptor, F_SETFD, FD_CLOEXEC) == 0
            && setsockopt(descriptor, IPPROTO_IP, IP_MULTICAST_IF, &interface, socklen_t(MemoryLayout<in_addr>.size)) == 0
            && setsockopt(descriptor, IPPROTO_IP, IP_MULTICAST_TTL, &hops, 1) == 0
            && withUnsafePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
            } == 0
        guard isReady else {
            Darwin.close(descriptor)
            return nil
        }
        let (stream, continuation) = AsyncStream<(packet: Data, sender: Data)>.makeStream(bufferingPolicy: .bufferingOldest(32))
        let source = DispatchSource.makeReadSource(fileDescriptor: descriptor, queue: DispatchQueue(label: "local.macdm.torrent.ssdp"))
        source.setEventHandler {
            var sender = sockaddr_in()
            var length = socklen_t(MemoryLayout<sockaddr_in>.size)
            var packet = Data(count: 2_049)
            let count = packet.withUnsafeMutableBytes { buffer in
                withUnsafeMutablePointer(to: &sender) {
                    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { recvfrom(descriptor, buffer.baseAddress, buffer.count, 0, $0, &length) }
                }
            }
            guard count > 0, sender.sin_family == sa_family_t(AF_INET) else { return }
            packet.count = count
            continuation.yield((packet, withUnsafeBytes(of: sender.sin_addr) { Data($0) }))
        }
        source.setCancelHandler {
            Darwin.close(descriptor)
            continuation.finish()
        }
        source.activate()
        answers = stream
        self.descriptor = descriptor
        self.source = source
        self.network = network
    }

    deinit { source.cancel() }
    func close() { source.cancel() }

    /// 0, or why it was not sent.
    func send(_ packet: Data, to target: PeerAddress) -> Int32 {
        guard !source.isCancelled, !target.isIPv6, network.maySend(to: target.ip) else { return EACCES }
        var address = Self.address(target.ip, port: target.port)
        let sent = packet.withUnsafeBytes { bytes in
            withUnsafePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    sendto(descriptor, bytes.baseAddress, bytes.count, 0, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
        }
        return sent == packet.count ? 0 : errno
    }

    private static func address(_ ip: Data, port: UInt16) -> sockaddr_in {
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = port.bigEndian
        withUnsafeMutableBytes(of: &address.sin_addr) { $0.copyBytes(from: ip.prefix(4)) }
        return address
    }
}

/// Text of the elements of a small XML document. No entities from outside, no document types, and
/// limits on depth.
final class SmallXML: NSObject, XMLParserDelegate {
    /// `path` is made of local names, from the root down.
    private let onElement: (_ path: [String], _ text: String) -> Void
    private let onEnd: (_ path: [String]) -> Void
    private var path: [String] = []
    private var texts: [String] = []

    private init(_ onElement: @escaping ([String], String) -> Void, _ onEnd: @escaping ([String]) -> Void) {
        self.onElement = onElement
        self.onEnd = onEnd
    }

    /// False when the document is damaged or refused. `onEnd` follows `onElement` for each element.
    static func read(_ data: Data, onElement: @escaping ([String], String) -> Void, onEnd: @escaping ([String]) -> Void = { _ in }) -> Bool {
        // Entities can only be declared in a document type, and nobody needs one here. A zero byte
        // means UTF-16 or worse, in which the word would hide.
        guard !data.contains(0), data.firstRange(of: Data("<!DOCTYPE".utf8)) == nil, data.firstRange(of: Data("<!ENTITY".utf8)) == nil else { return false }
        let parser = XMLParser(data: data)
        parser.shouldResolveExternalEntities = false
        parser.externalEntityResolvingPolicy = .never
        let reader = SmallXML(onElement, onEnd)
        parser.delegate = reader
        return parser.parse()
    }

    func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?, qualifiedName: String?, attributes: [String: String]) {
        guard path.count < 64 else { return parser.abortParsing() }
        path.append(name.split(separator: ":").last.map(String.init) ?? name)
        texts.append("")
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        guard let last = texts.indices.last, texts[last].utf8.count < 4_096 else { return }
        texts[last] += string
    }

    func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) {
        guard let text = texts.popLast() else { return }
        onElement(path, text.trimmingCharacters(in: .whitespacesAndNewlines))
        onEnd(path)
        path.removeLast()
    }

    func parser(_ parser: XMLParser, foundInternalEntityDeclarationWithName name: String, value: String?) { parser.abortParsing() }
    func parser(_ parser: XMLParser, foundExternalEntityDeclarationWithName name: String, publicID: String?, systemID: String?) { parser.abortParsing() }
}

/// The part of a router that forwards ports.
struct UPnPService: Sendable, Equatable {
    static let types = ["WANIPConnection:1", "WANIPConnection:2", "WANPPPConnection:1"].map { "urn:schemas-upnp-org:service:" + $0 }

    enum Outcome: Sendable, Equatable {
        case done([String: String])
        /// `UPnPError`, or the HTTP status when there is none.
        case fault(Int)
        case noAnswer
    }

    var type: String
    var control: DeviceURL

    /// The services of a device description, in the order in which they are tried. Those whose
    /// address leads to another machine are left out.
    static func find(in description: Data, from location: DeviceURL) -> [UPnPService] {
        var base: String?
        var found: [(type: String, control: String)] = []
        var type: String?
        var control: String?
        let isValid = SmallXML.read(description) { path, text in
            if path.count == 2, path.last == "URLBase" { base = text }
            guard path.dropLast().last == "service" else { return }
            if path.last == "serviceType" { type = text }
            if path.last == "controlURL" { control = text }
        } onEnd: { path in
            guard path.last == "service" else { return }
            if let type, let control, types.contains(type), found.count < 16 { found.append((type, control)) }
            (type, control) = (nil, nil)
        }
        guard isValid else { return [] }
        return found.compactMap { entry in location.resolve(entry.control, base: base).map { UPnPService(type: entry.type, control: $0) } }
            .sorted { types.firstIndex(of: $0.type) ?? 0 < types.firstIndex(of: $1.type) ?? 0 }
    }

    static func envelope(_ type: String, _ action: String, _ arguments: [(String, String)]) -> Data {
        func escape(_ text: String) -> String {
            text.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;").replacingOccurrences(of: ">", with: "&gt;")
        }
        let body = arguments.map { "<\($0)>\(escape($1))</\($0)>" }.joined()
        return Data(("<?xml version=\"1.0\"?>\r\n<s:Envelope xmlns:s=\"http://schemas.xmlsoap.org/soap/envelope/\" "
            + "s:encodingStyle=\"http://schemas.xmlsoap.org/soap/encoding/\"><s:Body><u:\(action) xmlns:u=\"\(type)\">\(body)</u:\(action)></s:Body></s:Envelope>\r\n").utf8)
    }

    func call(_ action: String, _ arguments: [(String, String)] = [], in network: ForwardingNetwork, _ time: TimeSource) async throws(ForwardingError) -> Outcome {
        let headers = [("Content-Type", "text/xml; charset=\"utf-8\""), ("SOAPAction", "\"\(type)#\(action)\"")]
        guard let reply = try await network.request("POST", control, headers: headers, body: Self.envelope(type, action, arguments), time) else { return .noAnswer }
        return Self.outcome(reply, action)
    }

    static func outcome(_ reply: HTTPReply, _ action: String) -> Outcome {
        var values: [String: String] = [:]
        var code: Int?
        let isValid = SmallXML.read(reply.body) { path, text in
            if path.last == "errorCode" { code = Int(text) }
            if path.dropLast().last == action + "Response", values.count < 32, let name = path.last { values[name] = text }
        }
        guard reply.status == 200 else { return .fault((isValid ? code : nil) ?? reply.status) }
        // Some routers answer a successful call with nothing at all.
        return .done(isValid ? values : [:])
    }

    static func reason(_ code: Int) -> String {
        switch code {
        case 401: "unknown action"
        case 402: "arguments not accepted"
        case 501: "action failed"
        case 606: "not authorised"
        case 718: "the port is in use by another device"
        case 725: "only permanent forwarding is supported"
        case 728: "no more ports can be forwarded"
        default: "error \(code)"
        }
    }
}
