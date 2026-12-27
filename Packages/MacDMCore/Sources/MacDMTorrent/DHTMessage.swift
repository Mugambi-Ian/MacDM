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
        /// Of either family (BEP 32).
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
    /// Which contacts the sender of a query asks for (`want`, BEP 32). Empty: those of the family it uses.
    var wanted: Set<DHTFamily> = []
    /// Where the sender of a response sees us (`ip`, BEP 42).
    var ownAddress: PeerAddress?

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
            wanted = Set((arguments["want"]?.listValue ?? []).prefix(8).compactMap { item in DHTFamily.allCases.first { $0.wantName == item.stringValue } })
        case "r":
            guard let fields = value["r"], let id = Self.id(fields["id"]) else { return nil }
            var response = Response(id: id)
            response.contacts = DHTFamily.allCases.flatMap { family in
                fields[family.contactsKey]?.bytesValue.map { family.contacts($0, limit: Self.maximumContacts) } ?? []
            }
            response.peers = (fields["values"]?.listValue ?? []).prefix(Self.maximumPeers).compactMap { item in
                item.bytesValue.flatMap { $0.count == family.peerLength ? PeerAddress(compact: $0) : nil }
            }.filter(family.contains)
            response.token = fields["token"]?.bytesValue.flatMap { $0.isEmpty || $0.count > Self.maximumToken ? nil : $0 }
            body = .response(response)
            ownAddress = value["ip"]?.bytesValue.flatMap { PeerAddress(compact: $0) }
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

    static func encode(_ query: Query, from id: NodeID, transaction: Data, wanting families: Set<DHTFamily> = []) -> Data {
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
        if !families.isEmpty { arguments["want"] = .list(families.map(\.wantName).sorted().map(Bencode.string)) }
        return Bencode.object(["t": .bytes(transaction), "y": .string("q"), "q": .string(method), "a": .object(arguments),
                               "v": .bytes(Data(ClientIdentity.nodeVersion))]).encoded()
    }

    /// `asker` is told how we see it.
    static func encode(_ response: Response, transaction: Data, to asker: PeerAddress? = nil) -> Data {
        var fields: [String: Bencode] = ["id": .bytes(response.id.bytes)]
        for family in DHTFamily.allCases {
            let contacts = response.contacts.filter { family.contains($0.address) }
            if !contacts.isEmpty { fields[family.contactsKey] = .bytes(family.encode(contacts)) }
        }
        if !response.peers.isEmpty { fields["values"] = .list(response.peers.map { .bytes($0.compactForm) }) }
        if let token = response.token { fields["token"] = .bytes(token) }
        var message: [String: Bencode] = ["t": .bytes(transaction), "y": .string("r"), "r": .object(fields)]
        if let asker { message["ip"] = .bytes(asker.compactForm) }
        return Bencode.object(message).encoded()
    }

    static func encode(_ error: ErrorCode, transaction: Data) -> Data {
        Bencode.object(["t": .bytes(transaction), "y": .string("e"), "e": .list([.integer(error.rawValue), .string(error.text)])]).encoded()
    }
}
