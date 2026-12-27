import Foundation
import MacDMModels

/// The extension handshake (BEP 10), message id 0.
struct ExtensionHandshake: Sendable, Equatable {
    /// Extension name to the id the sender wants to receive it under.
    var messages: [String: UInt8] = [:]
    var client: String?
    /// The sender's listening port.
    var port: UInt16?
    /// How many requests the sender keeps queued.
    var requestQueue: Int?
    /// Everything, for the handlers: `metadata_size` and the like.
    var fields: Bencode = .dictionary([:])

    /// nil when malformed. Entries that make no sense are left out.
    init?(_ payload: Data) {
        guard let value = try? BencodeDecoder.decode(payload), value.dictionaryValue != nil else { return nil }
        fields = value
        for (name, id) in value["m"]?.dictionaryValue ?? [:] {
            guard messages.count < 64, let name = String(bytes: name, encoding: .utf8), name.utf8.count <= 64,
                  let id = id.integerValue, (1...255).contains(id)
            else { continue }
            messages[name] = UInt8(id)
        }
        client = value["v"]?.stringValue.map { String($0.unicodeScalars.filter { $0.properties.generalCategory != .control }.prefix(64).map(Character.init)) }
        port = value["p"]?.integerValue.flatMap { UInt16(exactly: $0) }.flatMap { $0 == 0 ? nil : $0 }
        requestQueue = value["reqq"]?.integerValue.map { Int(min(max($0, 1), 2_000)) }
    }

    static func encode(messages: [String: UInt8], port: UInt16?, extra: [String: Bencode]) -> Data {
        var fields = extra
        fields["m"] = .object(messages.mapValues { .integer(Int64($0)) })
        fields["v"] = .string(ClientIdentity.name)
        fields["reqq"] = .integer(Int64(TorrentSession.advertisedQueue))
        if let port { fields["p"] = .integer(Int64(port)) }
        return Bencode.object(fields).encoded()
    }
}

/// Handles one extension for one torrent. Registered in `TorrentEnvironment.extensions`; the
/// session gives it a message id, announces it, and routes messages. Every call is made on the
/// session's queue. A payload is untrusted and at most 1 MiB.
protocol PeerExtension: AnyObject {
    /// For example `ut_metadata`.
    var name: String { get }
    /// True: never announced or used for private torrents (peer exchange).
    var isForbiddenForPrivateTorrents: Bool { get }
    /// Whether to list it in the handshake for a new peer.
    func isOffered(_ host: ExtensionHost) -> Bool
    /// Extra fields for our handshake, such as `metadata_size`.
    func handshakeFields(_ host: ExtensionHost) -> [String: Bencode]
    /// The peer supports this extension. May be called again when it sends another handshake.
    func peerReady(_ peer: SourceID, _ handshake: ExtensionHandshake, _ host: ExtensionHost)
    /// False: the message breaks the protocol and the peer is disconnected.
    func receive(_ payload: Data, from peer: SourceID, _ host: ExtensionHost) -> Bool
    func peerGone(_ peer: SourceID, _ host: ExtensionHost)
    /// Four times a second.
    func tick(_ now: Duration, _ host: ExtensionHost)
    /// An outgoing connection could not be made.
    func connectionFailed(to address: PeerAddress, _ host: ExtensionHost)
}

extension PeerExtension {
    var isForbiddenForPrivateTorrents: Bool { false }
    func isOffered(_ host: ExtensionHost) -> Bool { true }
    func handshakeFields(_ host: ExtensionHost) -> [String: Bencode] { [:] }
    func peerGone(_ peer: SourceID, _ host: ExtensionHost) {}
    func tick(_ now: Duration, _ host: ExtensionHost) {}
    func connectionFailed(to address: PeerAddress, _ host: ExtensionHost) {}
}

/// Fetches the `info` dictionary of a magnet link from peers (BEP 9). It hands the result to
/// `ExtensionHost.metadataArrived`.
protocol MetadataFetching: PeerExtension {
    /// The session has no metadata; called once, before any peer.
    func begin(_ infoHash: InfoHash, _ host: ExtensionHost)
}

/// Finds peers by other means than trackers, for example the DHT. One object for all torrents.
/// Never asked about private torrents.
protocol PeerSourcing: Sendable {
    var kind: PeerOrigin { get }
    /// The UDP port of our own node, for `port` messages. nil: not running, or not the DHT.
    var nodePort: UInt16? { get }
    /// `port` is asked before each announcement; nil when nobody could connect to us. `found` may be called any number of times, on any queue, until `stop`.
    func start(_ infoHash: InfoHash, port: @escaping @Sendable () -> UInt16?, found: @escaping @Sendable ([PeerAddress]) -> Void)
    func stop(_ infoHash: InfoHash)
    /// The owner asks for more peers.
    func refresh(_ infoHash: InfoHash)
    /// The peer sent a `port` message: it runs a DHT node there.
    func nodeOffered(_ address: PeerAddress)
}

extension PeerSourcing {
    var nodePort: UInt16? { nil }
    func refresh(_ infoHash: InfoHash) {}
}

/// How an address became known.
enum PeerOrigin: Sendable, Hashable {
    case tracker, magnet, resume, incoming, dht, exchange, local
    /// "Add Peer…".
    case owner

    var source: TorrentProgress.PeerRow.Source? {
        switch self {
        case .tracker: .tracker
        case .magnet: .magnet
        case .resume: .resume
        case .incoming: .incoming
        case .dht: .dht
        case .exchange: .exchange
        case .local: .local
        case .owner: nil
        }
    }
}

/// What an extension may do with its session. Only valid on the session's queue.
final class ExtensionHost {
    unowned let owner: TorrentSession
    private var session: TorrentSession { owner }

    init(_ session: TorrentSession) { owner = session }

    /// False when the peer is gone or does not support the extension.
    @discardableResult
    func send(_ payload: Data, extension name: String, to peer: SourceID) -> Bool {
        session.assumeIsolated { $0.sendExtended(payload, name, to: peer) }
    }

    /// The `info` bytes of the torrent, once known.
    var rawInfo: Data? { session.assumeIsolated { ($0.content?.metainfo ?? $0.hashWork.pending)?.rawInfo } }
    var isPrivate: Bool { session.assumeIsolated { $0.isPrivate } }

    /// False when the bytes do not match the info-hash; they are ignored then. Otherwise the session
    /// takes over, and fails the job if the torrent is not acceptable.
    func metadataArrived(_ rawInfo: Data) -> Bool { session.assumeIsolated { $0.metadataArrived(rawInfo) } }

    /// The metadata is coming in: the session waits longer for the rest.
    func metadataProgressed() { session.assumeIsolated { $0.metadataProgressed() } }

    /// Peers learned through peer exchange.
    func addPeers(_ entries: [PeerExchangeMessage.Entry], from sharer: SourceID) {
        session.assumeIsolated { session in
            session.addPeers(entries.map(\.address), .exchange)
            for entry in entries where session.known[entry.address]?.origin == .exchange {
                session.known[entry.address]?.hints = entry.flags
                var sharers = session.known[entry.address]?.sharedBy.filter { $0 != sharer && session.peers[$0] != nil } ?? []
                sharers.append(sharer)
                session.known[entry.address]?.sharedBy = Array(sharers.suffix(KnownPeer.maximumSharers))
            }
        }
    }

    var now: Duration { session.assumeIsolated { $0.now } }

    /// Where the peer's connection comes from.
    func remote(of peer: SourceID) -> PeerAddress? { session.assumeIsolated { $0.peers[peer]?.stream.remote } }

    /// Counts bytes against the upload limit. Returns how long to wait before sending more.
    func chargeUpload(_ bytes: Int) -> Duration { session.assumeIsolated { SessionLimits.delay($0.limits.upload, bytes) } }

    /// The peer lied. Three strikes ban it.
    func strike(_ peer: SourceID) { session.assumeIsolated { $0.strike(peer) } }

    /// What a strike against the peer is counted under: the same after it has connected again.
    func banKey(of peer: SourceID) -> PeerAddress? { session.assumeIsolated { $0.peers[peer]?.identity.address.banKey } }

    /// Connected peers with the addresses others can reach them at.
    var connectedPeers: [(id: SourceID, address: PeerAddress?, isSeed: Bool, isOutgoing: Bool)] {
        session.assumeIsolated { $0.peers.values.filter(\.isReady).map { ($0.id, $0.listenAddress, $0.wantsNothing, !$0.isIncoming) } }
    }
}
