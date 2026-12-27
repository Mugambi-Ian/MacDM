import Foundation

/// The KRPC messages of BEP 5.
struct DHTMessage: Sendable, Equatable {
    /// Larger packets are dropped unread (spec/13 section 8.1 item 7).
    static let maximumPacket = 1_500
    /// Transaction ids are echoed, so a long one is refused rather than repeated.
    static let maximumTransaction = 32
    static let maximumToken = 128
    /// Taken from one message, whatever it holds.
    static let maximumContacts = 16
    static let maximumPeers = 100

    enum Query: Sendable, Equatable {
        case ping
        case findNode(target: NodeID)
        case getPeers(infoHash: NodeID)
        /// `port` nil: the port the packet came from.
        case announcePeer(infoHash: NodeID, port: UInt16?, token: Data)
        /// A method we do not know.
        case unknown
    }

    struct Response: Sendable, Equatable {
        var id: NodeID
        var contacts: [DHTContact] = []
        var peers: [PeerAddress] = []
        var token: Data?
    }

    enum ErrorCode: Int64, Sendable {
        case protocolError = 203, unknownMethod = 204
        var text: String { self == .protocolError ? "Protocol Error" : "Method Unknown" }
    }

    enum Body: Sendable, Equatable {
        /// `isReadOnly`: the sender does not answer queries (BEP 43).
        case query(Query, from: NodeID, isReadOnly: Bool)
        case response(Response)
        /// The other side refused. The code does not matter to us.
        case failure
    }

    var transaction: Data
    var body: Body

    /// nil for anything that is not a well-formed message; there is no answer to those.
    init?(_ packet: Data, family: DHTFamily) {
        guard packet.count <= Self.maximumPacket, let value = try? BencodeDecoder.decode(packet, limit: Self.maximumPacket),
              let transaction = value["t"]?.bytesValue, (1...Self.maximumTransaction).contains(transaction.count)
        else { return nil }
        self.transaction = transaction
        switch value["y"]?.stringValue {
        case "q":
            guard let arguments = value["a"], let id = Self.id(arguments["id"]), let query = Self.query(value["q"]?.bytesValue, arguments)
            else { return nil }
            body = .query(query, from: id, isReadOnly: value["ro"]?.integerValue == 1)
        case "r":
            guard let fields = value["r"], let id = Self.id(fields["id"]) else { return nil }
            var response = Response(id: id)
            response.contacts = fields[family.contactsKey]?.bytesValue.map { family.contacts($0, limit: Self.maximumContacts) } ?? []
            response.peers = (fields["values"]?.listValue ?? []).prefix(Self.maximumPeers).compactMap { item in
                item.bytesValue.flatMap { $0.count == family.peerLength ? PeerAddress(compact: $0) : nil }
            }.filter(family.contains)
            response.token = fields["token"]?.bytesValue.flatMap { $0.isEmpty || $0.count > Self.maximumToken ? nil : $0 }
            body = .response(response)
        case "e":
            guard value["e"]?.listValue != nil else { return nil }
            body = .failure
        default: return nil
        }
    }

    private static func id(_ value: Bencode?) -> NodeID? { value?.bytesValue.flatMap { NodeID($0) } }

    private static func query(_ method: Data?, _ arguments: Bencode) -> Query? {
        guard let method, !method.isEmpty else { return nil }
        switch String(decoding: method, as: UTF8.self) {
        case "ping": return .ping
        case "find_node": return id(arguments["target"]).map { .findNode(target: $0) }
        case "get_peers": return id(arguments["info_hash"]).map { .getPeers(infoHash: $0) }
        case "announce_peer":
            guard let hash = id(arguments["info_hash"]), let token = arguments["token"]?.bytesValue, token.count <= maximumToken else { return nil }
            if let implied = arguments["implied_port"]?.integerValue, implied != 0 { return .announcePeer(infoHash: hash, port: nil, token: token) }
            guard let port = arguments["port"]?.integerValue.flatMap({ UInt16(exactly: $0) }), port != 0 else { return nil }
            return .announcePeer(infoHash: hash, port: port, token: token)
        default: return .unknown
        }
    }

    // MARK: Encoding

    static func encode(_ query: Query, from id: NodeID, transaction: Data) -> Data {
        var arguments: [String: Bencode] = ["id": .bytes(id.bytes)]
        let method: String
        switch query {
        case .ping, .unknown: method = "ping"
        case .findNode(let target):
            method = "find_node"
            arguments["target"] = .bytes(target.bytes)
        case .getPeers(let hash):
            method = "get_peers"
            arguments["info_hash"] = .bytes(hash.bytes)
        case .announcePeer(let hash, let port, let token):
            method = "announce_peer"
            arguments["info_hash"] = .bytes(hash.bytes)
            arguments["implied_port"] = .integer(port == nil ? 1 : 0)
            arguments["port"] = .integer(Int64(port ?? 1))
            arguments["token"] = .bytes(token)
        }
        return Bencode.object(["t": .bytes(transaction), "y": .string("q"), "q": .string(method), "a": .object(arguments),
                               "v": .bytes(Data(ClientIdentity.nodeVersion))]).encoded()
    }

    static func encode(_ response: Response, family: DHTFamily, transaction: Data) -> Data {
        var fields: [String: Bencode] = ["id": .bytes(response.id.bytes)]
        if !response.contacts.isEmpty { fields[family.contactsKey] = .bytes(family.encode(response.contacts)) }
        if !response.peers.isEmpty { fields["values"] = .list(response.peers.map { .bytes($0.compactForm) }) }
        if let token = response.token { fields["token"] = .bytes(token) }
        return Bencode.object(["t": .bytes(transaction), "y": .string("r"), "r": .object(fields)]).encoded()
    }

    static func encode(_ error: ErrorCode, transaction: Data) -> Data {
        Bencode.object(["t": .bytes(transaction), "y": .string("e"), "e": .list([.integer(error.rawValue), .string(error.text)])]).encoded()
    }
}
