import CryptoKit
import Foundation

/// Write tokens (BEP 5): an address must show the token we sent it before it may announce, which
/// proves that packets reach it. They are made from a secret, so nothing is kept per address.
struct DHTTokens: Sendable {
    static let rotation = Duration.seconds(5 * 60)
    static let length = 8

    private var secret = DHTTokens.randomSecret()
    private var previous = DHTTokens.randomSecret()
    private var changed: Duration

    init(now: Duration) { changed = now }

    private static func randomSecret() -> [UInt8] { (0..<20).map { _ in .random(in: .min ... .max) } }

    /// Tokens stay valid for one more period after the secret has changed.
    mutating func rotate(_ now: Duration) {
        guard now - changed >= Self.rotation else { return }
        previous = now - changed >= Self.rotation * 2 ? Self.randomSecret() : secret
        secret = Self.randomSecret()
        changed = now
    }

    private static func token(_ secret: [UInt8], _ address: PeerAddress) -> Data {
        Data(Insecure.SHA1.hash(data: Data(secret) + address.ip).prefix(length))
    }

    func token(for address: PeerAddress) -> Data { Self.token(secret, address) }
    func isValid(_ token: Data, for address: PeerAddress) -> Bool {
        token == Self.token(secret, address) || token == Self.token(previous, address)
    }
}

/// Peers that others have announced to us.
struct DHTPeerStore: Sendable {
    static let maximumHashes = 1_000
    static let maximumPeers = 100
    static let lifetime = Duration.seconds(30 * 60)
    /// So that one host cannot use up the space for everybody.
    static let maximumPerHost = 100

    private var peers: [NodeID: [PeerAddress: Duration]] = [:]
    private var countByHost: [PeerAddress: Int] = [:]

    var hashCount: Int { peers.count }

    /// False when there is no room.
    @discardableResult
    mutating func add(_ address: PeerAddress, to hash: NodeID, _ now: Duration) -> Bool {
        if peers[hash]?[address] != nil {
            peers[hash]?[address] = now
            return true
        }
        guard peers[hash] != nil || peers.count < Self.maximumHashes, countByHost[address.banKey, default: 0] < Self.maximumPerHost else { return false }
        if let list = peers[hash], list.count >= Self.maximumPeers, let oldest = list.min(by: { $0.value < $1.value })?.key { remove(oldest, from: hash) }
        peers[hash, default: [:]][address] = now
        countByHost[address.banKey, default: 0] += 1
        return true
    }

    private mutating func remove(_ address: PeerAddress, from hash: NodeID) {
        guard peers[hash]?.removeValue(forKey: address) != nil else { return }
        if peers[hash]?.isEmpty == true { peers[hash] = nil }
        let count = countByHost[address.banKey, default: 1] - 1
        countByHost[address.banKey] = count > 0 ? count : nil
    }

    /// A random choice, so that everybody gets asked.
    func peers(for hash: NodeID, limit: Int, with asker: PeerAddress, _ now: Duration) -> [PeerAddress] {
        Array((peers[hash] ?? [:]).filter { now - $0.value < Self.lifetime && $0.key.maySpread(with: asker) }.keys.shuffled().prefix(limit))
    }

    mutating func expire(_ now: Duration) {
        for (hash, list) in peers {
            for (address, time) in list where now - time >= Self.lifetime { remove(address, from: hash) }
        }
    }
}

/// How many questions we listen to (spec/13 section 8.1 item 7). Counts in windows of one second;
/// the table of hosts is empty at the start of each, and never larger than the total.
struct DHTQueryLimiter: Sendable {
    static let perSecond = 200
    static let perHost = 20

    private var windowStart = Duration.zero
    private var total = 0
    private var byHost: [PeerAddress: Int] = [:]

    mutating func allows(_ address: PeerAddress, _ now: Duration) -> Bool {
        if now - windowStart >= .seconds(1) {
            windowStart = now
            total = 0
            byHost = [:]
        }
        guard total < Self.perSecond, byHost[address.banKey, default: 0] < Self.perHost else { return false }
        total += 1
        byHost[address.banKey, default: 0] += 1
        return true
    }
}

/// `dht.dat`: our node id and good nodes, one set per address family, bencoded.
struct DHTFile: Sendable, Equatable {
    static let maximumNodes = 300
    private static let sizeLimit = 64 * 1024

    var id: NodeID
    var contacts: [DHTContact]

    init(id: NodeID, contacts: [DHTContact]) {
        self.id = id
        self.contacts = contacts
    }

    /// nil when missing or damaged: the node then starts afresh.
    init?(_ url: URL, family: DHTFamily) {
        guard let data = TorrentFiles.read(url, limit: Self.sizeLimit), let value = try? BencodeDecoder.decode(data, limit: Self.sizeLimit),
              let id = value[family.idKey]?.bytesValue.flatMap({ NodeID($0) })
        else { return nil }
        self.id = id
        contacts = value[family.contactsKey]?.bytesValue.map { family.contacts($0, limit: Self.maximumNodes) } ?? []
    }

    /// Keeps what the file says about the other family.
    func save(to url: URL, family: DHTFamily) throws {
        let data = TorrentFiles.read(url, limit: Self.sizeLimit)
        var fields = data.flatMap { try? BencodeDecoder.decode($0, limit: Self.sizeLimit) }?.dictionaryValue ?? [:]
        fields[Data(family.idKey.utf8)] = .bytes(id.bytes)
        fields[Data(family.contactsKey.utf8)] = .bytes(family.encode(Array(contacts.prefix(Self.maximumNodes))))
        try TorrentFiles.write(Bencode.dictionary(fields).encoded(), to: url)
    }
}
