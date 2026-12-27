import Foundation

/// One DHT node for one address family (BEP 5). It has no socket, clock, or file of its own: packets,
/// time, and router addresses are handed in, and packets go out through `send`. Not thread-safe; its
/// owner confines it to one queue.
final class DHTNode {
    static let queryTimeout = Duration.seconds(5)
    /// How often a torrent is looked up and announced again.
    static let announceInterval = Duration.seconds(15 * 60)
    /// After a lookup that found no peers, or that fewer than 8 nodes answered; doubles up to the
    /// interval above. Two that start at the same time would otherwise miss each other for 15 minutes.
    static let retryInterval = Duration.seconds(15)
    /// The owner can ask for a lookup this often.
    static let lookupPause = Duration.seconds(60)
    static let enoughNodes = 8
    static let bootstrapBackOff: [Duration] = [1, 2, 5, 15].map { .seconds($0 * 60) }
    static let maximumLookups = 4
    private static let maximumPending = 512
    /// An unknown host is pinged at most this often, however many packets carry its address.
    private static let probeInterval = Duration.seconds(60)
    private static let maximumProbes = 1_000
    private static let checksPerTick = 4

    /// A question may be spoofed to make us send the answer to somebody else. Until its address has
    /// answered us, or shown a token, an answer is at most this many times as long as the question.
    static let amplificationLimit = 3
    static let maximumResponse = 1_000
    private static let maximumPeersPerResponse = 50

    private enum Purpose {
        case ping
        case lookup(Int)
        case announce
    }

    private struct Pending {
        var address: PeerAddress
        /// Who should answer. nil when we only have an address.
        var id: NodeID?
        var purpose: Purpose
        var sent: Duration
        /// A bootstrap router. Those serve everybody and must not be kept in tables.
        var isRouter = false
    }

    private enum Goal {
        case bootstrap(usesRouters: Bool)
        case refresh
        case torrent(NodeID)
    }

    private struct Search {
        var lookup: DHTLookup
        var goal: Goal
        var hasFoundPeers = false
    }

    private struct Torrent {
        /// What to announce; nil when nobody could connect to us.
        var port: @Sendable () -> UInt16?
        var found: @Sendable ([PeerAddress]) -> Void
        var nextLookup: Duration
        var isLooking = false
        var lastLookup: Duration?
        /// How many nodes we knew at the last lookup.
        var nodesThen = 0
        /// Unsatisfying lookups in a row.
        var poorLookups = 0
    }

    private enum Bootstrap { case idle, running, waitingForRouters }

    let family: DHTFamily
    let id: NodeID

    // The node for the other family, if there is one (BEP 32), and the owner of both.
    /// Whether the other one knows few nodes, so that ours should be asked for some.
    var needsForeignContacts: () -> Bool = { false }
    var foundForeignContacts: ([DHTContact], Duration) -> Void = { _, _ in }
    /// Nodes of the other family for somebody who wants them.
    var foreignContacts: (_ target: NodeID, _ asker: PeerAddress, Duration) -> [DHTContact] = { _, _, _ in [] }
    /// Enough nodes agree on how they see us.
    var foundOwnAddress: (PeerAddress) -> Void = { _ in }
    private var vote = AddressVote()
    private(set) var table: DHTRoutingTable
    private(set) var store = DHTPeerStore()
    private var tokens: DHTTokens
    private var limiter = DHTQueryLimiter()
    private let isAllowed: (PeerAddress) -> Bool
    private let send: (Data, PeerAddress) -> Void
    /// Asks the owner for the addresses of the public routers; `routersFound` must follow.
    private let askForRouters: () -> Void

    private var pending: [Data: Pending] = [:]
    private var searches: [Int: Search] = [:]
    private var nextSearch = 0
    private var torrents: [NodeID: Torrent] = [:]
    private var probes: [PeerAddress: Duration] = [:]
    private var bootstrap = Bootstrap.idle
    private var bootstrapFailures = 0
    private var nextBootstrap: Duration
    private var routersAllowed: Duration
    /// The first attempt is over, so torrents may be looked up with whatever there is.
    private var hasBootstrapped = false
    private var nextExpiry: Duration

    init(family: DHTFamily = .ipv4, id: NodeID, known: [DHTContact], now: Duration, isAllowed: @escaping (PeerAddress) -> Bool,
         askForRouters: @escaping () -> Void, send: @escaping (Data, PeerAddress) -> Void) {
        self.family = family
        self.id = id
        self.isAllowed = isAllowed
        self.askForRouters = askForRouters
        self.send = send
        table = DHTRoutingTable(ownID: id, now: now)
        tokens = DHTTokens(now: now)
        nextBootstrap = now
        routersAllowed = now
        nextExpiry = now + .seconds(60)
        for contact in known where family.contains(contact.address) && isAllowed(contact.address) { table.load(contact) }
    }

    var pendingCount: Int { pending.count }
    var searchCount: Int { searches.count }

    // MARK: Torrents

    func addTorrent(_ hash: NodeID, port: @escaping @Sendable () -> UInt16?, found: @escaping @Sendable ([PeerAddress]) -> Void, _ now: Duration) {
        torrents[hash] = Torrent(port: port, found: found, nextLookup: now)
    }

    func removeTorrent(_ hash: NodeID) {
        torrents[hash] = nil
        // Nothing more is asked about it; answers still on their way no longer match a search.
        searches = searches.filter { if case .torrent(hash) = $0.value.goal { false } else { true } }
    }

    /// The owner wants more peers. At most once a minute.
    func lookUpSoon(_ hash: NodeID, _ now: Duration) {
        guard let torrent = torrents[hash], let last = torrent.lastLookup else { return }
        torrents[hash]?.nextLookup = min(torrent.nextLookup, max(now, last + Self.lookupPause))
    }

    // MARK: Time

    /// Twice a second.
    func tick(_ now: Duration) {
        tokens.rotate(now)
        if now >= nextExpiry {
            nextExpiry = now + .seconds(60)
            store.expire(now)
            probes = probes.filter { now - $0.value < Self.probeInterval }
        }
        for (transaction, question) in pending where now - question.sent >= Self.queryTimeout {
            pending[transaction] = nil
            unanswered(question, now)
        }
        if bootstrap == .idle, now >= nextBootstrap, table.goodCount(now) < Self.enoughNodes || !hasBootstrapped { startBootstrap(now) }
        for contact in table.checks(now, limit: Self.checksPerTick) where !ask(.ping, contact.address, contact.id, .ping, now) {
            table.failed(contact, now)
        }
        if hasBootstrapped || table.goodCount(now) >= Self.enoughNodes { startTorrentLookups(now) }
        if hasBootstrapped, searches.count < Self.maximumLookups, let target = table.refreshTarget(now) {
            start(.refresh, DHTLookup(target: target, seeds: table.seeds(for: target, count: DHTLookup.width, now)), now)
        }
        for key in Array(searches.keys) { advance(key, now) }
    }

    private func startTorrentLookups(_ now: Duration) {
        let known = table.isEmpty ? 0 : max(1, table.goodCount(now))
        // Early, when we know enough nodes only now, or any at all.
        let due = torrents.filter { _, torrent in
            guard !torrent.isLooking else { return false }
            let isLate = torrent.poorLookups > 0 && (torrent.nodesThen == 0 ? known > 0 : torrent.nodesThen < Self.enoughNodes && known >= Self.enoughNodes)
            return torrent.nextLookup <= now || isLate
        }
            .sorted { $0.value.nextLookup < $1.value.nextLookup }
        for (hash, _) in due {
            guard searches.count < Self.maximumLookups else { return }
            torrents[hash]?.isLooking = true
            torrents[hash]?.lastLookup = now
            torrents[hash]?.nodesThen = known
            start(.torrent(hash), DHTLookup(target: hash, seeds: table.seeds(for: hash, count: DHTLookup.width * 2, now)), now)
        }
    }

    // MARK: Bootstrap

    private func startBootstrap(_ now: Duration) {
        guard !table.isEmpty else { return needRouters(now) }
        bootstrap = .running
        start(.bootstrap(usesRouters: false), DHTLookup(target: id, seeds: table.seeds(for: id, count: DHTFile.maximumNodes, now)), now)
    }

    /// Spec/13 section 8.1 item 4: only when everything else gives fewer than 8 good nodes.
    private func needRouters(_ now: Duration) {
        guard now >= routersAllowed else { return bootstrapEnded(now) }
        bootstrap = .waitingForRouters
        askForRouters()
    }

    func routersFound(_ addresses: [PeerAddress], _ now: Duration) {
        guard bootstrap == .waitingForRouters else { return }
        let routers = addresses.filter { family.contains($0) && isAllowed($0) }.prefix(16)
        guard !routers.isEmpty else { return bootstrapEnded(now) }
        bootstrap = .running
        start(.bootstrap(usesRouters: true),
              DHTLookup(target: id, seeds: table.seeds(for: id, count: DHTLookup.width, now), routers: Array(routers)), now)
    }

    private func bootstrapEnded(_ now: Duration) {
        table.fillBuckets()
        bootstrap = .idle
        hasBootstrapped = true
        let wait = Self.bootstrapBackOff[min(bootstrapFailures, Self.bootstrapBackOff.count - 1)]
        nextBootstrap = now + wait
        if table.goodCount(now) >= Self.enoughNodes {
            bootstrapFailures = 0
        } else if now >= routersAllowed {
            bootstrapFailures += 1
            routersAllowed = now + wait
        }
    }

    /// A peer runs a node at this address (its `port` message).
    func offer(_ address: PeerAddress, _ now: Duration) { probe(address, nil, now) }

    /// Somebody told our sibling of these. They are pinged before they count.
    func consider(_ contacts: [DHTContact], _ now: Duration) {
        guard table.goodCount(now) < Self.enoughNodes else { return }
        for contact in contacts where family.contains(contact.address) && isAllowed(contact.address) && contact.id != id { table.load(contact) }
        if !table.isEmpty { nextBootstrap = min(nextBootstrap, now + .seconds(2)) }
    }

    /// Pings a host we have not heard, to find out whether packets reach it and what its id is.
    private func probe(_ address: PeerAddress, _ id: NodeID?, _ now: Duration) {
        guard address.port != 0, family.contains(address), isAllowed(address), !table.hasProven(address, now) else { return }
        guard probes[address.banKey].map({ now - $0 >= Self.probeInterval }) ?? (probes.count < Self.maximumProbes) else { return }
        probes[address.banKey] = now
        ask(.ping, address, id, .ping, now)
    }

    // MARK: Asking

    @discardableResult
    private func ask(_ query: DHTMessage.Query, _ address: PeerAddress, _ id: NodeID?, _ purpose: Purpose, isRouter: Bool = false, _ now: Duration) -> Bool {
        guard pending.count < Self.maximumPending else { return false }
        // Random, and long enough that an answer cannot be guessed by someone who does not see ours.
        var transaction: Data
        repeat { transaction = Data((0..<4).map { _ in UInt8.random(in: .min ... .max) }) } while pending[transaction] != nil
        pending[transaction] = Pending(address: address, id: id, purpose: purpose, sent: now, isRouter: isRouter)
        var wanted: Set<DHTFamily> = []
        switch query {
        case .findNode, .getPeers: if needsForeignContacts() { wanted = Set(DHTFamily.allCases) }
        default: break
        }
        send(DHTMessage.encode(query, from: self.id, transaction: transaction, wanting: wanted), address)
        return true
    }

    private func start(_ goal: Goal, _ lookup: DHTLookup, _ now: Duration) {
        nextSearch += 1
        searches[nextSearch] = Search(lookup: lookup, goal: goal)
        advance(nextSearch, now)
    }

    private func advance(_ key: Int, _ now: Duration) {
        guard var search = searches[key] else { return }
        let next = search.lookup.next(now)
        searches[key] = search
        let query: DHTMessage.Query = if case .torrent(let hash) = search.goal { .getPeers(infoHash: hash) } else { .findNode(target: search.lookup.target) }
        for (id, address) in next where !ask(query, address, id, .lookup(key), isRouter: id == nil, now) { search.lookup.failed(address) }
        searches[key] = search
        guard search.lookup.isFinished(now) else { return }
        searches[key] = nil
        finished(search, now)
    }

    private func finished(_ search: Search, _ now: Duration) {
        switch search.goal {
        case .refresh: break
        case .bootstrap(let usedRouters):
            if table.goodCount(now) < Self.enoughNodes, !usedRouters { needRouters(now) } else { bootstrapEnded(now) }
        case .torrent(let hash):
            guard let torrent = torrents[hash] else { return }
            torrents[hash]?.isLooking = false
            let isPoor = search.lookup.answers < DHTLookup.width || !search.hasFoundPeers
            torrents[hash]?.poorLookups = isPoor ? min(torrent.poorLookups + 1, 10) : 0
            torrents[hash]?.nextLookup = now + (isPoor ? min(Self.retryInterval * (1 << torrent.poorLookups), Self.announceInterval) : Self.announceInterval)
            guard let port = torrent.port(), port != 0 else { return }
            for (contact, token) in search.lookup.announceTargets {
                ask(.announcePeer(infoHash: hash, port: port, token: token), contact.address, contact.id, .announce, now)
            }
        }
    }

    private func unanswered(_ question: Pending, _ now: Duration) {
        if let id = question.id { table.failed(DHTContact(id: id, address: question.address), now) }
        if case .lookup(let key) = question.purpose {
            searches[key]?.lookup.failed(question.address)
            advance(key, now)
        }
    }

    // MARK: Receiving

    func receive(_ packet: Data, from address: PeerAddress, _ now: Duration) {
        guard packet.count <= DHTMessage.maximumPacket, address.port != 0, family.contains(address), isAllowed(address),
              let message = DHTMessage(packet, family: family)
        else { return }
        switch message.body {
        case .query(let query, let sender, let isReadOnly):
            guard sender != id, limiter.allows(address, now) else { return }
            answer(query, message.transaction, DHTContact(id: sender, address: address), packet.count, wanted: message.wanted, now)
            if !isReadOnly, table.asked(DHTContact(id: sender, address: address), now) { probe(address, sender, now) }
        case .response(let response):
            // Only from the address we asked, and only once.
            guard let question = pending[message.transaction], question.address == address else { return }
            pending[message.transaction] = nil
            if let own = message.ownAddress.flatMap({ vote.add($0, from: address) }) { foundOwnAddress(own) }
            answered(question, response, now)
        case .failure:
            guard let question = pending[message.transaction], question.address == address else { return }
            pending[message.transaction] = nil
            // A refused announcement says nothing about the node.
            if case .announce = question.purpose { return }
            unanswered(question, now)
        }
    }

    private func answered(_ question: Pending, _ response: DHTMessage.Response, _ now: Duration) {
        let address = question.address
        guard response.id != id else { return unanswered(question, now) }
        if let expected = question.id, expected != response.id {
            // Not the node we were told about. What it says about others does not count either.
            table.remove(DHTContact(id: expected, address: address))
            unanswered(question, now)
            heard(DHTContact(id: response.id, address: address), now)
            return
        }
        if !question.isRouter { heard(DHTContact(id: response.id, address: address), now) }
        guard case .lookup(let key) = question.purpose, let search = searches[key] else { return }
        let usable = response.contacts.filter { $0.id != id && isAllowed($0.address) && $0.address.maySpread(with: address) }
        let contacts = usable.filter { family.contains($0.address) }
        if contacts.count < usable.count { foundForeignContacts(usable.filter { !family.contains($0.address) }, now) }
        searches[key]?.lookup.answered(address, token: response.token, contacts)
        if case .torrent(let hash) = search.goal, let torrent = torrents[hash] {
            let peers = response.peers.filter { isAllowed($0) && $0.maySpread(with: address) }
            if !peers.isEmpty {
                searches[key]?.hasFoundPeers = true
                torrent.found(peers)
            }
        }
        advance(key, now)
    }

    private func heard(_ contact: DHTContact, _ now: Duration) {
        guard table.answered(contact, now) else { return }
        let count = table.goodCount(now)
        if count < Self.enoughNodes {
            // A newcomer while we know few others: ask it for its neighbours soon.
            nextBootstrap = min(nextBootstrap, now + .seconds(2))
        } else if count == Self.enoughNodes {
            // Now there is somebody to ask about the rest of the space.
            table.fillBuckets()
        }
    }

    // MARK: Answering

    private func answer(_ query: DHTMessage.Query, _ transaction: Data, _ asker: DHTContact, _ length: Int, wanted: Set<DHTFamily>, _ now: Duration) {
        let address = asker.address
        func contacts(near target: NodeID) -> [DHTContact] {
            let own = wanted.isEmpty || wanted.contains(family)
                ? table.shared(for: target, count: DHTRoutingTable.bucketSize, with: address, now) : []
            return own + (wanted.isEmpty || wanted == [family] ? [] : foreignContacts(target, address, now))
        }
        var response = DHTMessage.Response(id: id)
        var isProven = table.hasProven(address, now)
        switch query {
        case .ping: break
        case .unknown: return reply(DHTMessage.encode(.unknownMethod, transaction: transaction), to: address, length * Self.amplificationLimit)
        case .findNode(let target):
            response.contacts = contacts(near: target)
        case .getPeers(let hash):
            response.token = tokens.token(for: address)
            response.contacts = contacts(near: hash)
            response.peers = store.peers(for: hash, limit: Self.maximumPeersPerResponse, with: address, now)
        case .announcePeer(let hash, let port, let token):
            guard tokens.isValid(token, for: address), let peer = PeerAddress(ip: address.ip, port: port ?? address.port) else {
                return reply(DHTMessage.encode(.protocolError, transaction: transaction), to: address, length * Self.amplificationLimit)
            }
            isProven = true
            store.add(peer, to: hash, now)
        }
        let limit = isProven ? Self.maximumResponse : min(length * Self.amplificationLimit, Self.maximumResponse)
        reply(fit(response, transaction, address, limit), to: address, limit)
    }

    /// Leaves out contacts and peers, whichever takes more room, until the answer fits.
    private func fit(_ response: DHTMessage.Response, _ transaction: Data, _ address: PeerAddress, _ limit: Int) -> Data {
        var response = response
        var packet = DHTMessage.encode(response, transaction: transaction, to: address)
        while packet.count > limit, !(response.contacts.isEmpty && response.peers.isEmpty) {
            // Each peer takes two bytes more than its address for its length.
            let (contacts, peers) = (response.contacts.reduce(0) { $0 + NodeID.byteCount + $1.address.ip.count + 2 }, response.peers.count * (family.peerLength + 2))
            let excess = packet.count - limit
            if peers >= contacts {
                response.peers.removeLast(min(response.peers.count, max(1, min(excess, peers - contacts) / (family.peerLength + 2))))
            } else {
                response.contacts.removeLast()
            }
            packet = DHTMessage.encode(response, transaction: transaction, to: address)
        }
        return packet
    }

    private func reply(_ packet: Data, to address: PeerAddress, _ limit: Int) {
        guard packet.count <= limit else { return }
        send(packet, address)
    }
}
