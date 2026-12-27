import Foundation

/// What peer exchange says about a peer, one byte each on the wire (BEP 11).
struct PeerExchangeFlags: OptionSet, Sendable, Hashable {
    let rawValue: UInt8
    static let prefersEncryption = PeerExchangeFlags(rawValue: 0x01)
    static let isSeed = PeerExchangeFlags(rawValue: 0x02)
    static let supportsUTP = PeerExchangeFlags(rawValue: 0x04)
    static let supportsHolePunch = PeerExchangeFlags(rawValue: 0x08)
    /// Whoever sent this has connected to the peer.
    static let isReachable = PeerExchangeFlags(rawValue: 0x10)
}

/// The body of a `ut_pex` message.
struct PeerExchangeMessage: Sendable, Equatable {
    struct Entry: Sendable, Equatable {
        var address: PeerAddress
        var flags: PeerExchangeFlags = []
    }

    /// Read from one message, both address families together (spec/13 section 8.3).
    static let maximumReceived = 200
    static let maximumSent = 50

    var added: [Entry] = []
    var dropped: [PeerAddress] = []

    init(added: [Entry] = [], dropped: [PeerAddress] = []) {
        self.added = added
        self.dropped = dropped
    }

    /// nil when malformed. More addresses than allowed are left out.
    init?(_ payload: Data) {
        guard let value = try? BencodeDecoder.decode(payload), value.dictionaryValue != nil else { return nil }
        for (key, length) in [("added", 6), ("added6", 18)] {
            guard let list = Self.addresses(value[key], length, limit: Self.maximumReceived - added.count) else { return nil }
            let flags = value[key + ".f"]?.bytesValue.map { [UInt8]($0) } ?? []
            for (index, address) in list where address != nil {
                if let address { added.append(Entry(address: address, flags: index < flags.count ? PeerExchangeFlags(rawValue: flags[index]) : [])) }
            }
        }
        for (key, length) in [("dropped", 6), ("dropped6", 18)] {
            guard let list = Self.addresses(value[key], length, limit: Self.maximumReceived - dropped.count) else { return nil }
            dropped += list.compactMap(\.1)
        }
    }

    /// With their positions, which the flags follow. nil when the length is wrong; empty when absent.
    private static func addresses(_ value: Bencode?, _ length: Int, limit: Int) -> [(Int, PeerAddress?)]? {
        guard let value else { return [] }
        guard let data = value.bytesValue, data.count % length == 0 else { return nil }
        let bytes = [UInt8](data)
        return stride(from: 0, to: bytes.count, by: length).prefix(limit).enumerated().map { index, start in
            (index, PeerAddress(compact: bytes[start..<(start + length)]))
        }
    }

    var encoded: Data {
        var fields: [String: Bencode] = [:]
        for (suffix, isIPv6) in [("", false), ("6", true)] {
            let added = added.filter { $0.address.isIPv6 == isIPv6 }
            let dropped = dropped.filter { $0.isIPv6 == isIPv6 }
            // Some clients expect the IPv4 keys even when empty.
            guard !isIPv6 || !added.isEmpty || !dropped.isEmpty else { continue }
            fields["added" + suffix] = .bytes(added.reduce(into: Data()) { $0.append($1.address.compactForm) })
            fields["added\(suffix).f"] = .bytes(Data(added.map(\.flags.rawValue)))
            fields["dropped" + suffix] = .bytes(dropped.reduce(into: Data()) { $0.append($1.compactForm) })
        }
        return Bencode.object(fields).encoded()
    }
}

/// `ut_pex` (BEP 11): peers tell each other whom they are connected to. Never used for private
/// torrents, nor sent before the metadata shows that this is not one.
final class PeerExchange: PeerExtension {
    static let sendInterval = Duration.seconds(60)
    static let receiveInterval = Duration.seconds(30)
    /// Messages that come too soon are ignored; this many end the connection.
    private static let maximumEarly = 100

    private struct State {
        /// What the peer has been told and not told to forget.
        var told: Set<PeerAddress> = []
        var nextSend = Duration.zero
        var nextReceive = Duration.zero
        var early = 0
    }

    let name = "ut_pex"
    let isForbiddenForPrivateTorrents = true
    private let isEnabled: @Sendable () -> Bool
    private var states: [SourceID: State] = [:]
    private var nextRound = Duration.zero

    init(isEnabled: @escaping @Sendable () -> Bool) { self.isEnabled = isEnabled }

    func isOffered(_ host: ExtensionHost) -> Bool { isEnabled() && !host.isPrivate }

    func peerReady(_ peer: SourceID, _ handshake: ExtensionHandshake, _ host: ExtensionHost) {
        if states[peer] == nil { states[peer] = State() }
    }

    func peerGone(_ peer: SourceID, _ host: ExtensionHost) { states[peer] = nil }

    func receive(_ payload: Data, from peer: SourceID, _ host: ExtensionHost) -> Bool {
        guard isEnabled(), !host.isPrivate else { return true }
        let now = host.now
        var state = states[peer] ?? State()
        defer { states[peer] = state }
        guard now >= state.nextReceive else {
            state.early += 1
            return state.early < Self.maximumEarly
        }
        state.nextReceive = now + Self.receiveInterval
        guard let message = PeerExchangeMessage(payload) else { return false }
        guard let sender = host.remote(of: peer) else { return true }
        // `dropped` only says that the sender lost the connection, which is no reason for us not to try.
        host.addPeers(message.added.filter { $0.address.maySpread(with: sender) }, from: peer)
        return true
    }

    func tick(_ now: Duration, _ host: ExtensionHost) {
        // Once a second is often enough to look.
        guard now >= nextRound else { return }
        nextRound = now + .seconds(1)
        let due = states.filter { $0.value.nextSend <= now }
        guard !due.isEmpty, isEnabled(), host.rawInfo != nil, !host.isPrivate else { return }
        let connected = host.connectedPeers
        for (peer, state) in due {
            guard let receiver = host.remote(of: peer) else { continue }
            let own = connected.first { $0.id == peer }?.address
            var current: [PeerAddress: PeerExchangeFlags] = [:]
            for other in connected where other.id != peer {
                guard let address = other.address, address != own, address.maySpread(with: receiver) else { continue }
                var flags: PeerExchangeFlags = []
                if other.isSeed { flags.insert(.isSeed) }
                if other.isOutgoing { flags.insert(.isReachable) }
                flags.formUnion(host.transportFlags(of: other.id))
                current[address] = flags
            }
            let added = current.filter { !state.told.contains($0.key) }.prefix(PeerExchangeMessage.maximumSent)
            let dropped = state.told.filter { current[$0] == nil }.prefix(PeerExchangeMessage.maximumSent)
            guard !added.isEmpty || !dropped.isEmpty else { continue }
            let message = PeerExchangeMessage(added: added.map { .init(address: $0.key, flags: $0.value) }, dropped: Array(dropped))
            guard host.send(message.encoded, extension: name, to: peer) else { continue }
            states[peer]?.told.subtract(dropped)
            states[peer]?.told.formUnion(added.map(\.key))
            states[peer]?.nextSend = now + Self.sendInterval
        }
    }
}
