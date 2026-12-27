import Foundation
import MacDMTestSupport
import Synchronization
import Testing
@testable import MacDMTorrent

// The DHT without sockets: every packet passes through the test.

/// Addresses set aside for documentation; no packet of these tests leaves the process.
private func host(_ index: Int, port: UInt16 = 6_881) -> PeerAddress {
    PeerAddress(ip: [198, 18 + UInt8(index >> 16 & 1), UInt8(index >> 8 & 0xFF), UInt8(index & 0xFF)], port: port)!
}

private func id(_ fill: UInt8, _ last: UInt8 = 0) -> NodeID { NodeID(Array(repeating: fill, count: 19) + [last])! }

private func ascii(_ text: String) -> NodeID { NodeID(Array(text.utf8))! }

/// `#expect` for calls that change a value, which the macro does not allow.
private func check(_ condition: Bool, sourceLocation: SourceLocation = #_sourceLocation) { #expect(condition, sourceLocation: sourceLocation) }

/// Nodes that reach each other through a queue, on a clock of their own.
private final class Network {
    struct Packet { var data: Data; var from: PeerAddress; var to: PeerAddress; var at = Duration.zero }

    var now = Duration.zero
    var nodes: [PeerAddress: DHTNode] = [:]
    var log: [Packet] = []
    /// Hosts that do not answer.
    var dead: Set<PeerAddress> = []
    private var queue: [Packet] = []
    var routers: [PeerAddress] = []
    var routerRequests: [Duration] = []

    @discardableResult
    func add(_ address: PeerAddress, id: NodeID = .random(), known: [DHTContact] = [], isAllowed: @escaping (PeerAddress) -> Bool = { _ in true }) -> DHTNode {
        let node = DHTNode(id: id, known: known, now: now, isAllowed: isAllowed, askForRouters: { [unowned self] in
            routerRequests.append(now)
            waitingForRouters.append(address)
        }, send: { [unowned self] data, to in queue.append(Packet(data: data, from: address, to: to)) })
        nodes[address] = node
        return node
    }

    private var waitingForRouters: [PeerAddress] = []

    func deliver() {
        while true {
            for address in waitingForRouters { nodes[address]?.routersFound(routers.filter { $0 != address }, now) }
            waitingForRouters = []
            guard !queue.isEmpty else { return }
            let batch = queue
            queue = []
            for var packet in batch {
                packet.at = now
                log.append(packet)
                if !dead.contains(packet.to) { nodes[packet.to]?.receive(packet.data, from: packet.from, now) }
            }
        }
    }

    /// A longer step for long stretches of waiting.
    func run(_ duration: Duration, step: Duration = .milliseconds(500)) {
        let end = now + duration
        while now < end {
            for node in nodes.values { node.tick(now) }
            deliver()
            now += step
        }
    }

    /// Hands `data` to a node and returns what it sends because of it.
    func ask(_ node: PeerAddress, _ data: Data, from: PeerAddress) -> [Packet] {
        nodes[node]?.receive(data, from: from, now)
        defer { queue = [] }
        return queue
    }
}

private func query(_ query: DHTMessage.Query, from sender: NodeID = id(0x55), transaction: String = "aa") -> Data {
    DHTMessage.encode(query, from: sender, transaction: Data(transaction.utf8))
}

private func response(_ data: Data?) -> DHTMessage.Response? {
    guard let data, case .response(let response)? = DHTMessage(data, family: .ipv4)?.body else { return nil }
    return response
}

/// The simulated networks compute for seconds without a pause. On a queue of their own, at low
/// priority, they do not hold up the tests that measure real time.
@globalActor actor Simulation {
    static let shared = Simulation()
    private let queue = DispatchSerialQueue(label: "simulation", qos: .utility)
    nonisolated var unownedExecutor: UnownedSerialExecutor { queue.asUnownedSerialExecutor() }
}

@Suite(.serialized) @Simulation struct DHTTests {
    // MARK: Parts

    @Test func nodeIDsAndDistance() {
        let zero = NodeID(Data(count: 20))!
        for bit in 0..<160 {
            let other = zero.random(sharing: bit)
            #expect(zero.sharedBits(with: other) == bit)
            #expect(NodeID(other.bytes) == other)
        }
        #expect(zero.sharedBits(with: zero) == 160)
        #expect(id(1).distance(to: id(3)) == id(2, 0))
        #expect(id(0, 1) < id(0, 2) && zero < id(1))
        #expect(NodeID(Data(count: 19)) == nil && NodeID(Data(count: 21)) == nil)
    }

    /// The examples printed in BEP 5.
    @Test func publishedMessages() throws {
        func parse(_ text: String) -> DHTMessage.Body? { DHTMessage(Data(text.utf8), family: .ipv4)?.body }
        let (a, b) = (ascii("abcdefghij0123456789"), ascii("mnopqrstuvwxyz123456"))
        #expect(parse("d1:ad2:id20:abcdefghij0123456789e1:q4:ping1:t2:aa1:y1:qe") == .query(.ping, from: a, isReadOnly: false))
        #expect(parse("d1:rd2:id20:mnopqrstuvwxyz123456e1:t2:aa1:y1:re") == .response(.init(id: b)))
        #expect(parse("d1:ad2:id20:abcdefghij01234567896:target20:mnopqrstuvwxyz123456e1:q9:find_node1:t2:aa1:y1:qe")
            == .query(.findNode(target: b), from: a, isReadOnly: false))
        #expect(parse("d1:ad2:id20:abcdefghij01234567899:info_hash20:mnopqrstuvwxyz123456e1:q9:get_peers1:t2:aa1:y1:qe")
            == .query(.getPeers(infoHash: b), from: a, isReadOnly: false))
        #expect(parse("d1:rd2:id20:abcdefghij01234567895:token8:aoeusnth6:valuesl6:axje.u6:idhtnmee1:t2:aa1:y1:re")
            == .response(.init(id: a, peers: [PeerAddress(ip: Data("axje".utf8), port: 0x2E75)!, PeerAddress(ip: Data("idht".utf8), port: 0x6E6D)!], token: Data("aoeusnth".utf8))))
        #expect(parse("d1:ad2:id20:abcdefghij012345678912:implied_porti1e9:info_hash20:mnopqrstuvwxyz1234564:porti6881e5:token8:aoeusnthe1:q13:announce_peer1:t2:aa1:y1:qe")
            == .query(.announcePeer(infoHash: b, port: nil, token: Data("aoeusnth".utf8)), from: a, isReadOnly: false))
        #expect(parse("d1:eli201e23:A Generic Error Ocurrede1:t2:aa1:y1:ee") == .failure)
        #expect(parse("d1:ad2:id20:abcdefghij0123456789e1:q4:ping2:roi1e1:t2:aa1:y1:qe") == .query(.ping, from: a, isReadOnly: true))

        for bad in ["", "de", "d1:t2:aa1:y1:qe", "d1:ad2:id19:abcdefghij012345678e1:q4:ping1:t2:aa1:y1:qe", "d1:ad2:id20:abcdefghij0123456789e1:q4:ping1:t0:1:y1:qe",
                    "d1:ad2:id20:abcdefghij0123456789e1:q4:ping1:t40:\(String(repeating: "t", count: 40))1:y1:qe",
                    "d1:ad2:id20:abcdefghij01234567899:info_hash20:mnopqrstuvwxyz1234564:porti70000e5:token1:xe1:q13:announce_peer1:t2:aa1:y1:qe",
                    "d1:rd2:id20:mnopqrstuvwxyz123456e1:t2:aa1:y1:re "] {
            #expect(parse(bad) == nil, "\(bad)")
        }
        // Contacts that are not whole are not used at all.
        #expect(parse("d1:rd2:id20:mnopqrstuvwxyz1234565:nodes27:\(String(repeating: "x", count: 27))e1:t2:aa1:y1:re") == .response(.init(id: b)))

        let sent = [DHTMessage.Query.ping, .findNode(target: b), .getPeers(infoHash: b), .announcePeer(infoHash: b, port: 7, token: Data([1])), .announcePeer(infoHash: b, port: nil, token: Data())]
        for item in sent { #expect(DHTMessage(query(item, from: a), family: .ipv4)?.body == .query(item, from: a, isReadOnly: false)) }
        for family in [DHTFamily.ipv4, .ipv6] {
            let address = PeerAddress(ip: Array(repeating: UInt8(9), count: family == .ipv4 ? 4 : 16), port: 77)!
            let full = DHTMessage.Response(id: a, contacts: [DHTContact(id: b, address: address)], peers: [address], token: Data([5]))
            #expect(DHTMessage(DHTMessage.encode(full, transaction: Data([1])), family: family)?.body == .response(full))
        }
    }

    @Test func tokensRotate() {
        var tokens = DHTTokens(now: .zero)
        let token = tokens.token(for: host(1))
        #expect(tokens.isValid(token, for: host(1, port: 99)) && !tokens.isValid(token, for: host(2)))
        tokens.rotate(.seconds(299))
        #expect(tokens.token(for: host(1)) == token)
        tokens.rotate(.seconds(300))
        #expect(tokens.token(for: host(1)) != token && tokens.isValid(token, for: host(1)))
        tokens.rotate(.seconds(600))
        #expect(!tokens.isValid(token, for: host(1)))
        // After a long sleep nothing old is left.
        let last = tokens.token(for: host(1))
        tokens.rotate(.seconds(10_000))
        #expect(!tokens.isValid(last, for: host(1)))
        #expect(!tokens.isValid(Data(), for: host(1)))
    }

    @Test func storedPeersAreBounded() {
        var store = DHTPeerStore()
        for index in 0..<150 { store.add(host(index), to: id(1), .seconds(index)) }
        let peers = store.peers(for: id(1), limit: 1_000, with: host(9_999), .seconds(150))
        #expect(peers.count == 100 && !peers.contains(host(0)) && peers.contains(host(149)))
        #expect(store.peers(for: id(1), limit: 7, with: host(9_999), .seconds(150)).count == 7)
        for index in 0..<2_000 { store.add(host(1_000 + index), to: NodeID.random(), .seconds(150)) }
        #expect(store.hashCount == 1_000)
        store.expire(.seconds(149 + 1_800))
        #expect(store.peers(for: id(1), limit: 1_000, with: host(9_999), .seconds(149 + 1_800)).isEmpty && store.hashCount == 999)
        store.expire(.seconds(150 + 1_800))
        #expect(store.hashCount == 0)

        // One host cannot take all the room.
        for _ in 0..<500 { store.add(host(1), to: NodeID.random(), .seconds(5_000)) }
        #expect(store.hashCount == DHTPeerStore.maximumPerHost)
    }

    @Test func queriesAreLimited() {
        var limiter = DHTQueryLimiter()
        check((0..<100).count { _ in limiter.allows(host(1), .seconds(5)) } == 20)
        check((0..<1_000).count { limiter.allows(host(10 + $0), .seconds(5.5)) } == 180)
        check((0..<1_000).count { limiter.allows(host(10 + $0), .seconds(6)) } == 200)
    }

    // MARK: Routing table

    private let own = NodeID(Data(count: 20))!

    @Test func bucketsKeepGoodNodesAndReplaceBadOnes() throws {
        var table = DHTRoutingTable(ownID: own, now: .zero)
        let contacts = (0..<10).map { DHTContact(id: own.random(sharing: 3), address: host($0)) }
        for (index, contact) in contacts.enumerated() { check(table.answered(contact, .seconds(index)) == (index < 8)) }
        #expect(table.goodCount(.seconds(10)) == 8 && table.brokenInvariant == nil)
        // All good: nobody is checked, the newcomers wait.
        check(table.checks(.seconds(10), limit: 100).isEmpty)

        // The first is due for a check now, and does not answer.
        let late = Duration.seconds(15 * 60)
        check(table.checks(late, limit: 100) == [contacts[0]])
        check(table.checks(late, limit: 100).isEmpty)
        table.failed(contacts[0], late)
        check(table.checks(late, limit: 100) == [contacts[0]])
        table.failed(contacts[0], late)
        #expect(table.node(contacts[0]) == nil && table.node(contacts[9]) != nil)
        #expect(table.brokenInvariant == nil)

        // A node that answers its check stays.
        check(table.checks(late + .seconds(1), limit: 100) == [contacts[1]])
        table.answered(contacts[1], late + .seconds(1))
        #expect(table.node(contacts[1])?.quality(late + .seconds(2)) == .good)
        check(!table.answered(DHTContact(id: own, address: host(77)), late))
    }

    /// BEP 42: whoever chose an id to sit near a torrent gives way to those whose id fits their address.
    @Test func fullBucketsPreferIDsThatFitTheAddress() throws {
        let place = 2
        func secure(_ index: Int) -> DHTContact {
            while true {
                let contact = DHTContact(id: .secure(for: host(index)), address: host(index))
                if own.sharedBits(with: contact.id) == place { return contact }
            }
        }
        var table = DHTRoutingTable(ownID: own, now: .zero)
        let chosen = (0..<8).map { DHTContact(id: own.random(sharing: place), address: host($0)) }
        #expect(chosen.allSatisfy { !$0.isSecure })
        for contact in chosen { check(table.answered(contact, .zero)) }
        // Ids are made from three random bits and the address, so not every address reaches this bucket.
        let candidates = (100..<400).filter { index in
            (0..<8).contains { own.sharedBits(with: .secure(for: host(index), random: $0)) == place }
        }
        try #require(candidates.count >= 9)
        let fitting = candidates.prefix(9).map(secure)
        for contact in fitting.prefix(8) { check(table.answered(contact, .seconds(1))) }
        #expect(table.nodes.allSatisfy(\.contact.isSecure) && table.nodes.count == 8 && table.brokenInvariant == nil)
        // Not at the cost of each other, and never the other way round.
        check(!table.answered(fitting[8], .seconds(2)))
        check(!table.answered(DHTContact(id: own.random(sharing: place), address: host(50)), .seconds(2)))
        #expect(table.brokenInvariant == nil)
    }

    /// The nodes say in every answer how they see the one who asked.
    @Test func aNodeLearnsItsAddressFromOthers() {
        let network = Network()
        for index in 1...12 { network.add(host(index), known: index == 1 ? [] : [DHTContact(id: network.nodes[host(1)]!.id, address: host(1))]) }
        network.run(.seconds(60))
        let node = network.add(host(500), known: [DHTContact(id: network.nodes[host(1)]!.id, address: host(1))])
        var seen: [PeerAddress] = []
        node.foundOwnAddress = { seen.append($0) }
        network.run(.seconds(120))
        #expect(!seen.isEmpty && seen.allSatisfy { $0.ip == host(500).ip })
    }

    @Test func oneHostHasOnePlace() {
        var table = DHTRoutingTable(ownID: own, now: .zero)
        let first = DHTContact(id: own.random(sharing: 1), address: host(1))
        check(table.answered(first, .zero))
        for port in 1..<100 { check(!table.answered(DHTContact(id: own.random(sharing: port), address: host(1, port: UInt16(port))), .zero)) }
        // Nor does somebody else get the place of a good node by using its id.
        check(!table.answered(DHTContact(id: first.id, address: host(2)), .zero))
        check(!table.asked(DHTContact(id: first.id, address: host(2)), .zero))
        #expect(table.nodes.map(\.contact) == [first] && table.brokenInvariant == nil)
        // A node that moved is taken over once the old place has gone quiet.
        table.failed(first, .zero)
        table.failed(first, .zero)
        check(table.answered(DHTContact(id: first.id, address: host(2)), .zero))
        #expect(table.nodes.map(\.contact.address) == [host(2)] && table.brokenInvariant == nil)
    }

    @Test func nodesThatOnlyAskAreNeitherKeptNorPassedOn() {
        var table = DHTRoutingTable(ownID: own, now: .zero)
        check(table.asked(DHTContact(id: id(9), address: host(1)), .zero))
        #expect(table.isEmpty)
        table.load(DHTContact(id: id(8), address: host(2)))
        #expect(table.shared(for: id(8), count: 8, with: host(3), .zero).isEmpty)
        #expect(table.seeds(for: id(8), count: 8, .zero).count == 1)
        #expect(table.saved(limit: 300, .zero).isEmpty)
        table.answered(DHTContact(id: id(8), address: host(2)), .zero)
        #expect(table.shared(for: id(8), count: 8, with: host(3), .zero).count == 1 && table.saved(limit: 300, .zero).count == 1)
        // One from the owner's network is not told to strangers.
        table.answered(DHTContact(id: id(7), address: PeerAddress(host: "192.168.1.9", port: 1)!), .zero)
        #expect(table.shared(for: id(7), count: 8, with: host(3), .zero).count == 1)
        #expect(table.shared(for: id(7), count: 8, with: PeerAddress(host: "10.0.0.1", port: 1)!, .zero).count == 2)
    }

    @Test func quietBucketsAreRefreshed() throws {
        var table = DHTRoutingTable(ownID: own, now: .zero)
        check(table.refreshTarget(.seconds(3_600)) == nil)
        table.answered(DHTContact(id: own.random(sharing: 2), address: host(1)), .zero)
        table.answered(DHTContact(id: own.random(sharing: 5), address: host(2)), .seconds(600))
        check(table.refreshTarget(.seconds(899)) == nil)
        var shared: [Int] = []
        while let target = table.refreshTarget(.seconds(900)) { shared.append(own.sharedBits(with: target)) }
        #expect(shared == [0, 1, 2, 3, 4, 6])
        check(table.refreshTarget(.seconds(1_500)).map(own.sharedBits) == 5)
        table.fillBuckets()
        check((0..<7).allSatisfy { _ in table.refreshTarget(.seconds(1_500)) != nil } && table.refreshTarget(.seconds(1_500)) == nil)
    }

    // MARK: Lookup

    @Test func lookupAsksThreeAtATimeAndStopsAtTheClosest() {
        var random = SeededGenerator(state: 27)
        let target = id(0x42)
        let everyone = (0..<500).map { index in
            DHTContact(id: NodeID((0..<20).map { _ in UInt8.random(in: .min ... .max, using: &random) })!, address: host(index))
        }
        func closest(_ list: [DHTContact], _ count: Int, to point: NodeID) -> [DHTContact] {
            Array(list.sorted { $0.id.distance(to: point) < $1.id.distance(to: point) }.prefix(count))
        }
        var lookup = DHTLookup(target: target, seeds: Array(everyone.prefix(3)))
        var waiting: [PeerAddress] = []
        while !lookup.isFinished(.zero) {
            let next = lookup.next(.zero)
            waiting += next.map(\.address)
            #expect(waiting.count <= 3 && !waiting.isEmpty)
            guard !waiting.isEmpty else { return }
            let address = waiting.removeFirst()
            let node = everyone.first { $0.address == address }!
            // Knows its own neighbourhood, and a few others.
            let known = everyone.filter { ($0.address.ip.last ?? 0) % 16 == (address.ip.last ?? 0) % 16 } + closest(everyone, 20, to: node.id)
            lookup.answered(address, token: Data([1]), closest(known, 8, to: target))
        }
        #expect(lookup.contacted < 60)
        #expect(lookup.announceTargets.map(\.contact) == closest(everyone, 8, to: target))
    }

    @Test func lookupIsBounded() {
        // Every answer names 16 nodes that are closer still, and which do not exist.
        var lookup = DHTLookup(target: own, seeds: [DHTContact(id: id(0xFF), address: host(0))])
        var now = Duration.zero
        var made = 0
        var asked = 0
        while !lookup.isFinished(now) {
            for (_, address) in lookup.next(now) {
                asked += 1
                let lies = (0..<16).map { _ in
                    made += 1
                    return DHTContact(id: own.random(sharing: min(159, made / 16 + 1)), address: host(made))
                }
                if asked % 3 == 0 { lookup.failed(address) } else if asked % 3 == 1 { lookup.answered(address, token: nil, lies) }
            }
            now += .seconds(1)
            #expect(now < .seconds(300))
            if now >= .seconds(300) { return }
            // Those that never answer.
            if asked >= 100 { for index in 0..<made { lookup.failed(host(index)) } }
        }
        #expect(asked <= 100 && lookup.contacted == asked && lookup.announceTargets.isEmpty)

        // One address under many ids is asked once.
        var trap = DHTLookup(target: own, seeds: (0..<50).map { DHTContact(id: own.random(sharing: $0), address: host(1, port: UInt16($0 + 1))) })
        check(trap.next(.zero).count == 1)
        #expect(DHTLookup(target: own, seeds: []).isFinished(.zero))
    }

    @Test func deadNodesDoNotHoldUpALookup() {
        var lookup = DHTLookup(target: own, seeds: (0..<9).map { DHTContact(id: own.random(sharing: 20 - $0), address: host($0)) })
        check(lookup.next(.zero).count == 3)
        check(lookup.next(.milliseconds(900)).isEmpty)
        check(lookup.next(.seconds(1)).count == 3)
        // The first answer is late but counts.
        lookup.answered(host(0), token: Data([1]), [])
        #expect(lookup.announceTargets.count == 1)
    }

    // MARK: Nodes together

    @Test func aNetworkFormsFromOneNodeAndFindsPeers() throws {
        let network = Network()
        network.routers = [host(0)]
        for index in 0..<120 {
            network.add(host(index))
            network.run(.seconds(1))
        }
        network.run(.seconds(60))
        for node in network.nodes.values { #expect(node.table.brokenInvariant == nil && node.table.goodCount(network.now) >= 8) }

        let hash = id(0x77)
        let found = Mutex<Set<PeerAddress>>([])
        network.nodes[host(40)]?.addTorrent(hash, port: { 7_000 }, found: { _ in }, network.now)
        network.run(.seconds(5))
        // Kept by the 8 nodes closest to it.
        let holders = network.nodes.filter { $0.value.store.hashCount > 0 }.map(\.key)
        let closest = network.nodes.filter { $0.key != host(40) }.sorted { $0.value.id.distance(to: hash) < $1.value.id.distance(to: hash) }.prefix(8).map(\.key)
        #expect(Set(holders) == Set(closest))

        let start = network.log.count
        network.nodes[host(90)]?.addTorrent(hash, port: { nil }, found: { peers in found.withLock { $0.formUnion(peers) } }, network.now)
        network.run(.seconds(5))
        #expect(found.withLock { $0 } == [host(40, port: 7_000)])
        // Nobody listens on the second, so it is not announced.
        #expect(!network.log[start...].contains { $0.from == host(90) && String(decoding: $0.data, as: UTF8.self).contains("announce_peer") })
        #expect(network.log.allSatisfy { $0.data.count <= DHTNode.maximumResponse })
    }

    @Test func torrentsAreAnnouncedEveryFifteenMinutesUntilTheyEnd() {
        let network = Network()
        network.routers = [host(0)]
        for index in 0..<12 { network.add(host(index)) }
        network.run(.seconds(30))
        let node = network.nodes[host(5)]!
        network.nodes[host(9)]!.addTorrent(id(3), port: { 1 }, found: { _ in }, network.now)
        network.run(.seconds(5))
        func announcements() -> Int { network.log.count { $0.from == host(5) && String(decoding: $0.data, as: UTF8.self).contains("announce_peer") } }
        node.addTorrent(id(3), port: { 1_234 }, found: { _ in }, network.now)
        network.run(.seconds(5))
        network.run(.seconds(885), step: .seconds(5))
        #expect(announcements() == 8)
        network.run(.seconds(20))
        #expect(announcements() == 16)
        // Asked for by the owner: soon, but not more than once a minute.
        for _ in 0..<5 { node.lookUpSoon(id(3), network.now) }
        network.run(.seconds(40))
        #expect(announcements() == 16)
        network.run(.seconds(30))
        #expect(announcements() == 24)
        node.removeTorrent(id(3))
        let count = network.log.count
        network.run(.seconds(2_000), step: .seconds(5))
        #expect(!network.log[count...].contains { $0.from == host(5) && $0.data.range(of: id(3).bytes) != nil })
        // Refreshes went on, and everybody is still known.
        #expect(node.table.goodCount(network.now) >= 8)
    }

    @Test func aLookupThatFindsNobodyIsRepeatedSooner() {
        let network = Network()
        network.routers = [host(0)]
        for index in 0..<12 { network.add(host(index)) }
        network.run(.seconds(30))
        network.nodes[host(5)]!.addTorrent(id(3), port: { nil }, found: { _ in }, network.now)
        func lookups() -> [Int] {
            let times = network.log.filter { $0.from == host(5) && String(decoding: $0.data, as: UTF8.self).contains("get_peers") }.map { Int(($0.at - .seconds(30)).seconds) }
            return times.enumerated().filter { $0.offset == 0 || $0.element - times[$0.offset - 1] > 10 }.map(\.element)
        }
        network.run(.seconds(3_000), step: .seconds(1))
        #expect(zip(lookups(), [0, 15, 45, 105, 225, 465, 945, 1_845, 2_745]).allSatisfy { abs($0 - $1) < 15 } && lookups().count == 9, "\(lookups())")
    }

    @Test func routersAreAskedOnlyWhenNodesAreFew() {
        let network = Network()
        network.routers = [host(0)]
        for index in 0..<20 { network.add(host(index)) }
        network.run(.seconds(30))
        let known = network.nodes[host(3)]!.table.saved(limit: 300, network.now)
        #expect(known.count >= 8)
        network.routerRequests = []
        network.add(host(100), known: known)
        network.run(.seconds(3_600), step: .seconds(5))
        #expect(network.routerRequests.isEmpty)

        // Alone in the world: 1, 2, 5, then every 15 minutes.
        let alone = Network()
        alone.add(host(1))
        alone.run(.seconds(3_600))
        #expect(alone.routerRequests.map { Int($0.seconds) } == [0, 60, 180, 480, 1_380, 2_280, 3_180])
        #expect(alone.log.isEmpty)
    }

    @Test func aNodeOfferedByAPeerIsEnoughToStart() {
        let network = Network()
        network.routers = [host(0)]
        for index in 0..<20 { network.add(host(index)) }
        network.run(.seconds(30))
        network.routers = []
        let node = network.add(host(50))
        network.run(.seconds(5))
        #expect(node.table.isEmpty)
        let found = Mutex<[PeerAddress]>([])
        network.nodes[host(2)]?.addTorrent(id(4), port: { 99 }, found: { _ in }, network.now)
        node.addTorrent(id(4), port: { nil }, found: { peers in found.withLock { $0 += peers } }, network.now)
        node.offer(host(7), network.now)
        network.run(.seconds(15))
        #expect(node.table.goodCount(network.now) >= 8)
        #expect(found.withLock { $0.contains(host(2, port: 99)) })
    }

    @Test func anOutageDoesNotEmptyTheTable() {
        let network = Network()
        network.routers = [host(0)]
        for index in 0..<20 { network.add(host(index)) }
        network.run(.seconds(30))
        network.routers = []
        let node = network.nodes[host(4)]!
        network.dead = Set((0..<20).map { host($0) })
        network.run(.seconds(7_200), step: .seconds(5))
        #expect(node.table.goodCount(network.now) == 0 && !node.table.isEmpty)
        network.dead = []
        network.run(.seconds(1_000), step: .seconds(5))
        #expect(node.table.goodCount(network.now) >= 8)
    }

    // MARK: Strangers

    /// A node that knows 40 others, and 100 peers of one torrent.
    private func victim() -> (Network, NodeID) {
        let network = Network()
        network.routers = [host(0)]
        for index in 0..<40 { network.add(host(index)) }
        network.run(.seconds(30))
        let hash = id(0x31)
        for index in 0..<100 {
            let asker = host(5_000 + index)
            // One window of the limiter for every few.
            if index % 15 == 0 { network.now += .seconds(1) }
            let token = response(network.ask(host(1), query(.getPeers(infoHash: hash)), from: asker).first?.data)?.token ?? Data()
            _ = network.ask(host(1), query(.announcePeer(infoHash: hash, port: 80, token: token)), from: asker)
        }
        network.now += .seconds(1)
        return (network, hash)
    }

    @Test func answersToStrangersAreSmall() throws {
        let (network, hash) = victim()
        let stranger = host(9_000)
        var sizes: [Int] = []
        for (index, item) in [DHTMessage.Query.ping, .findNode(target: hash), .getPeers(infoHash: hash), .announcePeer(infoHash: hash, port: 1, token: Data([1])), .unknown].enumerated() {
            for transaction in ["a", "aaaa", String(repeating: "t", count: 32)] {
                network.now += .seconds(1)
                var data = query(item, transaction: transaction)
                if index == 4 { data = Data("d1:ad2:id20:abcdefghij0123456789e1:q1:x1:t\(transaction.count):\(transaction)1:y1:qe".utf8) }
                let sent = network.ask(host(1), data, from: stranger)
                let answers = sent.filter { !String(decoding: $0.data, as: UTF8.self).contains("4:ping") }
                #expect(answers.count == 1 && sent.allSatisfy { $0.to == stranger })
                // The ping that finds out about a new host goes out once a minute at most.
                #expect(sent.count <= 2)
                for answer in answers {
                    #expect(answer.data.count <= data.count * 3, "\(item)")
                    sizes.append(answer.data.count)
                }
            }
        }
        #expect((sizes.max() ?? 0) > 200)
        let small = response(network.ask(host(1), query(.getPeers(infoHash: hash)), from: stranger).first?.data)
        #expect(small?.peers.isEmpty == false && small?.contacts.isEmpty == false && small?.token?.count == 8)

        // One that has answered us gets more, within a packet.
        network.now += .seconds(1)
        let friend = try #require(network.nodes[host(1)]?.table.nodes.first?.contact)
        let full = try #require(network.ask(host(1), query(.getPeers(infoHash: hash), from: friend.id), from: friend.address).first?.data)
        #expect(full.count > 600 && full.count <= 1_000)
        #expect(response(full)?.peers.count == 50 && response(full)?.contacts.count == 8)
        #expect(try #require(network.nodes[host(1)]).table.goodCount(network.now) >= 15)
    }

    @Test func announcingNeedsTheTokenOfThatAddress() throws {
        let network = Network()
        let node = network.add(host(1))
        let hash = id(0x31)
        func token(_ address: PeerAddress) -> Data { response(network.ask(host(1), query(.getPeers(infoHash: hash)), from: address).first?.data)?.token ?? Data() }
        func announce(_ token: Data, _ address: PeerAddress, port: UInt16? = 80) -> Bool {
            let sent = network.ask(host(1), query(.announcePeer(infoHash: hash, port: port, token: token)), from: address)
            return response(sent.first?.data) != nil
        }
        let mine = token(host(2))
        #expect(!announce(mine, host(3)) && !announce(Data(), host(2)) && !announce(Data(count: 8), host(2)))
        #expect(node.store.hashCount == 0)
        #expect(announce(mine, host(2)) && announce(mine, host(2), port: nil))
        #expect(Set(node.store.peers(for: hash, limit: 9, with: host(3), .zero)) == [host(2, port: 80), host(2)])
        network.run(.seconds(601))
        #expect(!announce(mine, host(2)))
    }

    @Test func floodsAreDropped() {
        let network = Network()
        network.add(host(1))
        var answers = 0
        for index in 0..<2_000 { answers += network.ask(host(1), query(.findNode(target: id(1))), from: host(100 + index)).count { response($0.data) != nil } }
        #expect(answers == 200)
        network.now += .seconds(1)
        answers = 0
        for _ in 0..<2_000 { answers += network.ask(host(1), query(.ping), from: host(100)).count { response($0.data) != nil } }
        #expect(answers == 20)
        #expect(network.ask(host(1), Data(repeating: UInt8(ascii: "d"), count: 1_501), from: host(3)).isEmpty)
    }

    @Test func answersMustComeFromTheOneWhoWasAsked() throws {
        let network = Network()
        let node = network.add(host(1))
        node.offer(host(2), .zero)
        // Take the ping off the wire.
        let ping = try #require(network.ask(host(1), Data(), from: host(9)).first)
        #expect(ping.to == host(2))
        guard case .query(.ping, let sender, _)? = DHTMessage(ping.data, family: .ipv4)?.body, let transaction = DHTMessage(ping.data, family: .ipv4)?.transaction
        else { return #expect(Bool(false)) }
        #expect(sender == node.id && transaction.count == 4)
        func answer(_ id: NodeID, _ transaction: Data) -> Data { DHTMessage.encode(.init(id: id), transaction: transaction) }
        _ = network.ask(host(1), answer(id(7), transaction), from: host(3))
        _ = network.ask(host(1), answer(id(7), transaction), from: host(2, port: 1))
        _ = network.ask(host(1), answer(id(7), Data([1, 2, 3, 4])), from: host(2))
        #expect(node.table.isEmpty && node.pendingCount == 1)
        // Nor may it use our own id.
        _ = network.ask(host(1), answer(node.id, transaction), from: host(2))
        #expect(node.table.isEmpty && node.pendingCount == 0)
        // And only one answer counts.
        _ = network.ask(host(1), answer(id(7), transaction), from: host(2))
        #expect(node.table.isEmpty)
    }

    @Test func aNodeUnderAFalseIDIsNotBelieved() {
        let network = Network()
        // The liar tells us about a node near the target which is really somebody else.
        let hash = id(0x40)
        let honest = network.add(host(3), id: id(0xF0))
        let node = network.add(host(1), known: [DHTContact(id: hash, address: host(3))])
        node.addTorrent(hash, port: { 5 }, found: { _ in }, .zero)
        network.run(.seconds(3))
        #expect(node.table.nodes.map(\.contact) == [DHTContact(id: honest.id, address: host(3))])
        #expect(node.table.brokenInvariant == nil)
    }

    @Test func strangersCannotPointUsAtTheOwnersNetwork() {
        let router = PeerAddress(host: "192.168.1.1", port: 1_900)!
        let network = Network()
        let node = network.add(host(1), known: [DHTContact(id: id(9), address: host(2))])
        let found = Mutex<[PeerAddress]>([])
        node.addTorrent(id(1), port: { 5 }, found: { peers in found.withLock { $0 += peers } }, .zero)
        // Host 2 is played by hand.
        for _ in 0..<10 {
            node.tick(network.now)
            node.routersFound([], network.now)
            for packet in network.ask(host(1), Data(), from: host(9)) where packet.to == host(2) {
                #expect(packet.to != router)
                guard let transaction = DHTMessage(packet.data, family: .ipv4)?.transaction else { continue }
                let lies = DHTMessage.Response(id: id(9), contacts: [DHTContact(id: id(1, 1), address: router)], peers: [router, host(8)], token: Data([1]))
                let next = network.ask(host(1), DHTMessage.encode(lies, transaction: transaction), from: host(2))
                #expect(!next.contains { $0.to == router })
            }
            network.now += .milliseconds(500)
        }
        #expect(found.withLock { Set($0) } == [host(8)])
    }

    @Test func readOnlyNodesAreAnsweredButNotKept() {
        let network = Network()
        network.add(host(1))
        let sent = network.ask(host(1), Data("d1:ad2:id20:abcdefghij0123456789e1:q4:ping2:roi1e1:t2:aa1:y1:qe".utf8), from: host(2))
        #expect(sent.count == 1 && response(sent.first?.data) != nil)
    }

    @Test func T17_packetFuzz() {
        let (network, hash) = victim()
        let node = network.nodes[host(1)]!
        node.addTorrent(hash, port: { 5 }, found: { _ in }, network.now)
        var random = SeededGenerator(state: 17)
        let contacts = (0..<8).map { DHTContact(id: id(UInt8($0) + 1), address: host(3_000 + $0)) }
        let valid = [
            query(.ping), query(.findNode(target: hash)), query(.getPeers(infoHash: hash)), query(.announcePeer(infoHash: hash, port: 5, token: Data(count: 8))),
            DHTMessage.encode(.init(id: id(6), contacts: contacts, peers: contacts.map(\.address), token: Data([1, 2])), transaction: Data([0, 0, 0, 0])),
            DHTMessage.encode(.protocolError, transaction: Data([1])), Data("d1:rd6:valuesl6:abcdefli1eee2:id20:abcdefghij0123456789e1:t2:aa1:y1:re".utf8),
        ]
        var outstanding: [(Data, PeerAddress)] = []
        var received = 0
        for round in 0..<20_000 {
            if round % 50 == 0 {
                network.now += .milliseconds(500)
                node.tick(network.now)
            }
            var data = valid[Int.random(in: 0..<valid.count, using: &random)]
            var from = host(Int.random(in: 0..<4_000, using: &random), port: .random(in: 1 ... .max, using: &random))
            if round % 3 == 0, let (transaction, address) = outstanding.popLast() {
                // A mangled answer to a real question.
                let lies = contacts.map { DHTContact(id: $0.id.random(sharing: Int.random(in: 0..<160, using: &random)), address: host(Int.random(in: 0..<70_000, using: &random))) }
                data = DHTMessage.encode(.init(id: round % 2 == 0 ? node.id.random(sharing: Int.random(in: 0..<160, using: &random)) : id(6), contacts: lies,
                                               peers: lies.map(\.address), token: Data([9])), transaction: transaction)
                from = address
            }
            if round % 4 != 0 {
                var bytes = [UInt8](data)
                for _ in 0...Int.random(in: 0..<4, using: &random) {
                    switch Int.random(in: 0..<4, using: &random) {
                    case 0: bytes[Int.random(in: 0..<bytes.count, using: &random)] = .random(in: .min ... .max, using: &random)
                    case 1: bytes.removeLast(min(bytes.count - 1, Int.random(in: 0..<20, using: &random)))
                    case 2: bytes.insert(contentsOf: Array("99999999:".utf8), at: Int.random(in: 0..<bytes.count, using: &random))
                    default: bytes.insert(contentsOf: Array(repeating: UInt8(ascii: "l"), count: 200), at: Int.random(in: 0..<bytes.count, using: &random))
                    }
                }
                data = Data(bytes)
            }
            for packet in network.ask(host(1), data, from: from) {
                if case .query? = DHTMessage(packet.data, family: .ipv4)?.body, let transaction = DHTMessage(packet.data, family: .ipv4)?.transaction {
                    outstanding.append((transaction, packet.to))
                } else {
                    #expect(packet.to == from && packet.data.count <= DHTNode.maximumResponse)
                }
                received += 1
            }
            if round % 500 == 0 { #expect(node.table.brokenInvariant == nil) }
        }
        #expect(received > 1_000 && node.table.brokenInvariant == nil)
        #expect(node.pendingCount <= 512 && node.searchCount <= DHTNode.maximumLookups + 1 && node.store.hashCount <= 1_000)
        #expect(!node.table.nodes.contains { $0.contact.id == node.id })
    }
}
