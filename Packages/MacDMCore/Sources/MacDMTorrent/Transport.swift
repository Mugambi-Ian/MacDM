import Foundation
import MacDMModels
import Network

/// The connection under the peer wire protocol. TCP is the first kind; uTP and an encrypting wrapper
/// can take its place without the protocol code knowing.
///
/// Callbacks arrive in order, on any queue. After `close`, none is promised.
protocol ByteStream: AnyObject, Sendable {
    var remote: PeerAddress { get }
    var transport: TorrentProgress.PeerRow.Transport { get }
    var isEncrypted: Bool { get }
    /// Calls back once: nil when connected, or why not.
    func open(_ completion: @escaping @Sendable ((any Error)?) -> Void)
    /// Between `minimum` and `maximum` bytes, or fewer at the end. `isAtEnd` with or without data.
    func read(minimum: Int, maximum: Int, _ completion: @escaping @Sendable (_ data: Data, _ isAtEnd: Bool) -> Void)
    /// Calls back when the data has been handed on and more may follow. False: the stream is broken.
    func write(_ data: Data, _ completion: @escaping @Sendable (_ isOpen: Bool) -> Void)
    /// No more writes; what was written is still delivered.
    func finishWriting()
    func close()
}

extension ByteStream {
    var isEncrypted: Bool { false }
}

/// Makes outgoing connections. The one place to try several transports or to apply a proxy or a
/// blocklist.
protocol StreamConnecting: Sendable {
    /// nil when the address may not be contacted.
    func stream(to address: PeerAddress) -> (any ByteStream)?
}

final class TCPStream: ByteStream {
    let remote: PeerAddress
    let transport = TorrentProgress.PeerRow.Transport.tcp
    private let connection: NWConnection
    private let queue: DispatchQueue

    init(_ connection: NWConnection, remote: PeerAddress, queue: DispatchQueue) {
        self.connection = connection
        self.remote = remote
        self.queue = queue
    }

    static func parameters(loopbackOnly: Bool) -> NWParameters {
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        tcp.connectionTimeout = 10
        let parameters = NWParameters(tls: nil, tcp: tcp)
        parameters.preferNoProxies = true
        if loopbackOnly { parameters.requiredInterfaceType = .loopback }
        return parameters
    }

    func open(_ completion: @escaping @Sendable ((any Error)?) -> Void) {
        connection.stateUpdateHandler = { [connection] state in
            switch state {
            case .ready:
                connection.stateUpdateHandler = nil
                completion(nil)
            case .waiting(let error), .failed(let error):
                // `waiting` means refused or unreachable now; the session has its own back-off.
                connection.stateUpdateHandler = nil
                connection.cancel()
                completion(error)
            case .cancelled:
                connection.stateUpdateHandler = nil
                completion(CancellationError())
            default: break
            }
        }
        connection.start(queue: queue)
    }

    func read(minimum: Int, maximum: Int, _ completion: @escaping @Sendable (Data, Bool) -> Void) {
        connection.receive(minimumIncompleteLength: minimum, maximumLength: maximum) { data, _, isComplete, error in
            completion(data ?? Data(), isComplete || error != nil)
        }
    }

    func write(_ data: Data, _ completion: @escaping @Sendable (Bool) -> Void) {
        connection.send(content: data, completion: .contentProcessed { completion($0 == nil) })
    }

    func finishWriting() {
        connection.send(content: nil, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { _ in })
    }

    func close() { connection.cancel() }
}

struct TCPConnector: StreamConnecting {
    let policy: NetworkPolicy
    let queue: DispatchQueue

    func stream(to address: PeerAddress) -> (any ByteStream)? {
        guard policy.allowsPeer(address), let endpoint = address.endpoint else { return nil }
        policy.observe(.connection(host: address.hostText, port: address.port))
        let connection = NWConnection(to: endpoint, using: TCPStream.parameters(loopbackOnly: policy.loopbackOnly))
        return TCPStream(connection, remote: address, queue: queue)
    }
}

enum NetworkUse: Sendable, Hashable {
    case connection(host: String, port: UInt16)
    case listener
    case datagramSocket
    case datagram
    case trackerSession
}

/// Which hosts this module may contact. Every TCP connection, UDP packet, and tracker request asks
/// first. Tests use one that knows only this Mac.
public struct NetworkPolicy: Sendable {
    /// Listeners and connections are also tied to the loopback interface.
    public var loopbackOnly: Bool
    /// Trackers: a name or an address literal.
    public var allowsHost: @Sendable (_ host: String) -> Bool
    var allowsPeer: @Sendable (PeerAddress) -> Bool
    /// Addresses on this Mac and the local network that came with a torrent from elsewhere are not used
    /// as trackers and web seeds (`TrackerSchedule.isRefused`).
    var refusesNearby = false
    /// False while nobody can say whom the blocklist blocks. `allowsPeer` then refuses everybody, and what is
    /// known of peers is kept until it can be judged.
    var judgesPeers: @Sendable () -> Bool = { true }
    /// Asked before each UDP packet and each UDP socket. False while a proxy is used that cannot carry them.
    var allowsDatagrams: @Sendable () -> Bool = { true }
    /// Hears of every socket and packet this module makes. For tests.
    var observe: @Sendable (NetworkUse) -> Void = { _ in }

    /// Anything but addresses that cannot be a peer: trackers and peers must not make MacDM connect
    /// to services on this Mac.
    public static let live = NetworkPolicy(loopbackOnly: false, allowsHost: { _ in true }, allowsPeer: { $0.isUsablePeer }, refusesNearby: true)

    /// Web seeds come with torrents made by strangers, who must not make MacDM ask services on this Mac.
    /// `EngineWebSeeds` refuses redirects to nearer networks before it follows them; where a reply came
    /// from is judged here once more.
    func allowsWebSeed(_ host: String) -> Bool {
        guard allowsHost(host) else { return false }
        guard !loopbackOnly else { return true }
        let name = host.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "[]."))
        if let address = PeerAddress(host: name, port: 1) { return address.isUsablePeer }
        return !name.isEmpty && name != "localhost" && !name.hasSuffix(".localhost")
    }

    /// For tests. `allowsHost` is asked for every host, and what it refuses is not contacted.
    public static func loopback(allowsHost: @escaping @Sendable (String) -> Bool) -> NetworkPolicy {
        NetworkPolicy(loopbackOnly: true, allowsHost: allowsHost, allowsPeer: { $0.port != 0 && allowsHost($0.hostText) })
    }
}
