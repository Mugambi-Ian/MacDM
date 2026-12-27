import Foundation
import Synchronization

/// The body of a `ut_holepunch` message (BEP 55).
struct HolePunchMessage: Sendable, Equatable {
    enum Failure: UInt32, Sendable {
        /// The address makes no sense.
        case noSuchPeer = 1
        /// The relay has no connection to the target.
        case notConnected
        /// The target does not know this extension.
        case noSupport
        /// The target is the relay itself.
        case noSelf
    }

    enum Kind: Sendable, Equatable {
        /// To a relay: have this peer and me call each other.
        case rendezvous
        /// From a relay: call this peer now.
        case connect
        /// From a relay: it cannot be done. nil: a code we do not know.
        case error(Failure?)
    }

    var kind: Kind
    var address: PeerAddress

    init(_ kind: Kind, _ address: PeerAddress) {
        self.kind = kind
        self.address = address
    }

    /// nil when malformed or of an unknown type.
    init?(_ payload: Data) {
        let bytes = [UInt8](payload.prefix(32))
        guard bytes.count >= 2, bytes[1] <= 1 else { return nil }
        let length = bytes[1] == 0 ? 4 : 16
        guard bytes.count >= 4 + length, let address = PeerAddress(ip: bytes[2..<(2 + length)], port: UInt16(bytes[2 + length]) << 8 | UInt16(bytes[3 + length]))
        else { return nil }
        self.address = address
        // Some clients leave out the error code where there is no error.
        let code = bytes.count >= 8 + length ? bytes[(4 + length)..<(8 + length)].reduce(UInt32(0)) { $0 << 8 | UInt32($1) } : nil
        switch bytes[0] {
        case 0: kind = .rendezvous
        case 1: kind = .connect
        case 2:
            guard let code else { return nil }
            kind = .error(Failure(rawValue: code))
        default: return nil
        }
    }

    var encoded: Data {
        let (type, code): (UInt8, UInt32) = switch kind {
        case .rendezvous: (0, 0)
        case .connect: (1, 0)
        case .error(let failure): (2, failure?.rawValue ?? 0)
        }
        var data = Data([type, address.isIPv6 ? 1 : 0])
        data.append(address.compactForm)
        withUnsafeBytes(of: code.bigEndian) { data.append(contentsOf: $0) }
        return data
    }
}

/// Keeps strangers from using this client to send packets to an address of their choice. One for all
/// torrents, so that joining more of them does not raise the limits.
final class HolePunchLimiter: Sendable {
    enum Use: Hashable, Sendable {
        /// We relay for this host.
        case request(PeerAddress)
        /// This peer hears from us as its relay.
        case notice(PeerAddress)
        /// This relay tells us to call somebody.
        case order(PeerAddress)
        /// All relays together.
        case orders
        /// We call this address because a relay said so.
        case target(PeerAddress)

        /// How many at once, and how long until there may be one more.
        var allowance: (burst: Double, seconds: Double) {
            switch self {
            case .request: (10, 5)
            case .notice: (10, 2)
            case .order: (5, 10)
            case .orders: (20, 2)
            case .target: (1, 30)
            }
        }
    }

    /// With more hosts than this at the same time, new ones have to wait.
    static let maximumEntries = 2_000

    private struct Bucket { var level: Double; var at: Duration }
    private let buckets = Mutex<[Use: Bucket]>([:])

    /// Takes from all of them, or from none and returns false.
    func allows(_ uses: [Use], now: Duration) -> Bool {
        buckets.withLock { buckets in
            func level(_ use: Use) -> Double {
                let (burst, seconds) = use.allowance
                return buckets[use].map { min(burst, $0.level + (now - $0.at).seconds / seconds) } ?? burst
            }
            if buckets.count + uses.count > Self.maximumEntries {
                // A full bucket says no more than none.
                for use in Array(buckets.keys) where level(use) >= use.allowance.burst { buckets[use] = nil }
                guard buckets.count + uses.count <= Self.maximumEntries else { return false }
            }
            let levels = uses.map { ($0, level($0)) }
            guard levels.allSatisfy({ $0.1 >= 1 }) else { return false }
            for (use, level) in levels { buckets[use] = Bucket(level: level - 1, at: now) }
            return true
        }
    }
}

/// `ut_holepunch` (BEP 55, spec/13 section 20.4): two peers that cannot be called directly call each
/// other at the same moment, on the word of a third that both are connected to.
///
/// One object serves one torrent and knows only its peers, so nothing is relayed across torrents.
/// Private torrents do without it: their peers may only come from the tracker (BEP 27).
final class HolePunch: PeerExtension {
    /// How long a relay gets to answer.
    static let answerLimit = Duration.seconds(10)
    static let maximumPending = 20

    private struct Pending {
        var relay: SourceID
        var asked: Set<SourceID>
        var expires: Duration
    }

    static let extensionName = "ut_holepunch"
    let name = HolePunch.extensionName
    let isForbiddenForPrivateTorrents = true
    private let limiter: HolePunchLimiter
    private let isEnabled: @Sendable () -> Bool
    /// Peers we have asked a relay for.
    private var pending: [PeerAddress: Pending] = [:]

    init(limiter: HolePunchLimiter, isEnabled: @escaping @Sendable () -> Bool) {
        self.limiter = limiter
        self.isEnabled = isEnabled
    }

    func isOffered(_ host: ExtensionHost) -> Bool { isEnabled() && !host.isPrivate }
    func peerReady(_ peer: SourceID, _ handshake: ExtensionHandshake, _ host: ExtensionHost) {}

    func peerGone(_ peer: SourceID, _ host: ExtensionHost) {
        for (address, entry) in pending where entry.relay == peer { ask(for: address, except: entry.asked, host) }
    }

    func receive(_ payload: Data, from peer: SourceID, _ host: ExtensionHost) -> Bool {
        guard isEnabled(), !host.isPrivate, let message = HolePunchMessage(payload), let sender = host.remote(of: peer) else { return true }
        switch message.kind {
        case .rendezvous: relay(message.address, for: peer, sender, host)
        case .connect: call(message.address, asToldBy: peer, sender, host)
        case .error(let failure):
            guard let entry = pending[message.address], entry.relay == peer else { return true }
            switch failure {
            case .noSuchPeer, .notConnected, nil: ask(for: message.address, except: entry.asked, host)
            // No other relay will say anything else.
            case .noSupport, .noSelf: pending[message.address] = nil
            }
        }
        return true
    }

    // MARK: Initiator

    func connectionFailed(to address: PeerAddress, _ host: ExtensionHost) {
        guard isEnabled(), !host.isPrivate, pending[address] == nil, pending.count < Self.maximumPending else { return }
        ask(for: address, except: [], host)
    }

    /// Asks the next peer that shares `address`. Gives up when there is none.
    private func ask(for address: PeerAddress, except asked: Set<SourceID>, _ host: ExtensionHost) {
        pending[address] = nil
        guard let relay = host.sharers(of: address).last(where: { !asked.contains($0) && host.supports(name, $0) }),
              host.send(HolePunchMessage(.rendezvous, address).encoded, extension: name, to: relay)
        else { return }
        pending[address] = Pending(relay: relay, asked: asked.union([relay]), expires: host.now + Self.answerLimit)
    }

    func tick(_ now: Duration, _ host: ExtensionHost) {
        for (address, entry) in pending where now >= entry.expires { ask(for: address, except: entry.asked, host) }
    }

    // MARK: Relay

    private func relay(_ target: PeerAddress, for initiator: SourceID, _ sender: PeerAddress, _ host: ExtensionHost) {
        // Before the metadata is known, this may yet be a private torrent.
        guard host.rawInfo != nil, host.supports(name, initiator), limiter.allows([.request(sender.banKey)], now: host.now) else { return }
        func refuse(_ failure: HolePunchMessage.Failure) { host.send(HolePunchMessage(.error(failure), target).encoded, extension: name, to: initiator) }
        guard target.port != 0 else { return refuse(.noSuchPeer) }
        guard !host.isOurselves(target) else { return refuse(.noSelf) }
        guard let peer = host.peer(at: target) else { return refuse(.notConnected) }
        guard peer != initiator else { return refuse(.noSuchPeer) }
        guard host.supports(name, peer) else { return refuse(.noSupport) }
        guard let there = host.endpoint(of: peer), let here = host.endpoint(of: initiator), there.maySpread(with: here), here.maySpread(with: there)
        else { return refuse(.notConnected) }
        guard limiter.allows([.notice(there.banKey)], now: host.now) else { return }
        host.send(HolePunchMessage(.connect, here).encoded, extension: name, to: peer)
        host.send(HolePunchMessage(.connect, there).encoded, extension: name, to: initiator)
    }

    // MARK: Target, and initiator once more

    private func call(_ address: PeerAddress, asToldBy relay: SourceID, _ sender: PeerAddress, _ host: ExtensionHost) {
        // The port may be another than the one we asked for: the relay sees what the router made of it.
        let asked = pending.first { $0.value.relay == relay && $0.key.ip == address.ip && ($0.key == address || pending[address] == nil) }?.key
        if let asked {
            pending[asked] = nil
        } else {
            // Nobody asked for this, so it is the relay's word alone that sends packets there.
            guard address.port != 0, address.maySpread(with: sender), !host.isConnected(to: address),
                  limiter.allows([.order(sender.banKey), .orders, .target(address.banKey)], now: host.now)
            else { return }
        }
        host.punch(to: address)
    }
}

extension ExtensionHost {
    func supports(_ name: String, _ peer: SourceID) -> Bool { session { $0.peers[peer]?.handshake?.messages[name] != nil } }

    /// Connected peers that told us of this address, the latest last.
    func sharers(of address: PeerAddress) -> [SourceID] {
        session { session in session.known[address]?.sharedBy.filter { session.peers[$0]?.isReady == true } ?? [] }
    }

    /// Where uTP packets reach the peer. The port of an incoming TCP connection would not.
    func endpoint(of peer: SourceID) -> PeerAddress? {
        session { session in session.peers[peer].flatMap { $0.stream.transport == .utp ? $0.stream.remote : $0.listenAddress } }
    }

    /// The connected peer others know under this address.
    func peer(at address: PeerAddress) -> SourceID? {
        session { $0.peers.values.first { $0.isReady && ($0.listenAddress == address || $0.stream.remote == address) }?.id }
    }

    func isConnected(to address: PeerAddress) -> Bool { session { $0.known[address]?.connection != nil } || peer(at: address) != nil }
    func isOurselves(_ address: PeerAddress) -> Bool { session { $0.selfAddresses.contains(address) } }

    /// Calls the address over uTP, now. False when that is not possible.
    @discardableResult
    func punch(to address: PeerAddress) -> Bool { session { $0.punch(to: address) } }

    /// What peer exchange says about this peer besides where it is.
    func transportFlags(of peer: SourceID) -> PeerExchangeFlags {
        session { session in
            guard let peer = session.peers[peer] else { return [] }
            var flags: PeerExchangeFlags = []
            if peer.stream.isEncrypted { flags.insert(.prefersEncryption) }
            if peer.stream.transport == .utp { flags.insert(.supportsUTP) }
            if peer.handshake?.messages[HolePunch.extensionName] != nil { flags.formUnion([.supportsUTP, .supportsHolePunch]) }
            return flags
        }
    }

    private func session<T: Sendable>(_ body: @Sendable (isolated TorrentSession) -> T) -> T { owner.assumeIsolated { body($0) } }
}
