import Foundation

/// The nodes we know, in 160 buckets of 8 by how many leading bits their id shares with ours
/// (BEP 5). Pure: it gets the time and returns what to do.
///
/// Only nodes that have answered us get in, apart from those loaded from disk, which are not told to
/// anyone before they answer. One address has one place, so that a single host cannot fill the table.
struct DHTRoutingTable: Sendable {
    static let bucketCount = 160
    static let bucketSize = 8
    /// A node is good for this long after it was heard, and a bucket is fresh for as long.
    static let freshness = Duration.seconds(15 * 60)
    /// Questions in a row without an answer that make a node bad.
    static let badAfter = 2

    enum Quality: Sendable, Equatable { case good, questionable, bad }

    struct Node: Sendable {
        var contact: DHTContact
        var lastResponse: Duration?
        var lastQuery: Duration?
        var failures = 0
        /// A ping is on its way.
        var isBeingChecked = false

        /// Answered lately; or has ever answered and asked us something lately.
        func quality(_ now: Duration) -> Quality {
            if failures >= DHTRoutingTable.badAfter { return .bad }
            guard let lastResponse else { return .questionable }
            return now - max(lastResponse, lastQuery ?? lastResponse) < DHTRoutingTable.freshness ? .good : .questionable
        }
    }

    private struct Bucket {
        var nodes: [Node] = []
        /// Have answered, and wait for a place. Newest last.
        var spares: [Node] = []
        var lastChange: Duration
        var wantsNodes = false
    }

    let ownID: NodeID
    private var buckets: [Bucket]
    /// Buckets from here on have never held a node. Ids are random, so that is nearly all of them,
    /// and the table is gone through several times a second.
    private var used = 0
    /// By `banKey`.
    private var idByHost: [PeerAddress: NodeID] = [:]

    init(ownID: NodeID, now: Duration) {
        self.ownID = ownID
        buckets = Array(repeating: Bucket(lastChange: now), count: Self.bucketCount)
    }

    private func index(_ id: NodeID) -> Int? {
        let shared = ownID.sharedBits(with: id)
        return shared < Self.bucketCount ? shared : nil
    }

    var nodes: [Node] { buckets[..<used].flatMap(\.nodes) }
    var isEmpty: Bool { idByHost.isEmpty }
    func goodCount(_ now: Duration) -> Int { buckets[..<used].reduce(0) { $0 + $1.nodes.count { $0.quality(now) == .good } } }

    func node(_ contact: DHTContact) -> Node? {
        index(contact.id).flatMap { buckets[$0].nodes.first { $0.contact == contact } }
    }

    /// Has answered from this very address within the last 15 minutes.
    func hasProven(_ address: PeerAddress, _ now: Duration) -> Bool {
        guard let id = idByHost[address.banKey], let node = node(DHTContact(id: id, address: address)), let last = node.lastResponse else { return false }
        return now - last < Self.freshness
    }

    /// From disk: known, but not yet heard in this run.
    mutating func load(_ contact: DHTContact) {
        guard let index = index(contact.id), buckets[index].nodes.count < Self.bucketSize, idByHost[contact.address.banKey] == nil,
              !buckets[index].nodes.contains(where: { $0.contact.id == contact.id })
        else { return }
        buckets[index].nodes.append(Node(contact: contact))
        used = max(used, index + 1)
        idByHost[contact.address.banKey] = contact.id
    }

    /// The node answered a question of ours. True when it is new here.
    @discardableResult
    mutating func answered(_ contact: DHTContact, _ now: Duration) -> Bool {
        guard let index = index(contact.id) else { return false }
        if let position = buckets[index].nodes.firstIndex(where: { $0.contact == contact }) {
            buckets[index].nodes[position].lastResponse = now
            buckets[index].nodes[position].failures = 0
            buckets[index].nodes[position].isBeingChecked = false
            buckets[index].lastChange = now
            return false
        }
        // The same host under another id, or the same id at another address: whoever is good stays.
        if let id = idByHost[contact.address.banKey] {
            guard let old = self.index(id), let node = buckets[old].nodes.first(where: { $0.contact.id == id }) else { return false }
            guard node.quality(now) != .good || node.contact.address == contact.address else { return false }
            remove(node.contact)
        }
        if let node = buckets[index].nodes.first(where: { $0.contact.id == contact.id }) {
            guard node.quality(now) != .good else { return false }
            remove(node.contact)
        }
        if buckets[index].nodes.count >= Self.bucketSize {
            // A node whose id fits its address (BEP 42) is worth more than one that chose its place.
            guard let bad = buckets[index].nodes.first(where: { $0.quality(now) == .bad })
                ?? (contact.isSecure ? buckets[index].nodes.first { !$0.contact.isSecure } : nil)
            else {
                buckets[index].spares.removeAll { $0.contact.id == contact.id || $0.contact.address.banKey == contact.address.banKey }
                buckets[index].spares.append(Node(contact: contact, lastResponse: now))
                if buckets[index].spares.count > Self.bucketSize { buckets[index].spares.removeFirst() }
                return false
            }
            remove(bad.contact)
        }
        buckets[index].nodes.append(Node(contact: contact, lastResponse: now))
        used = max(used, index + 1)
        buckets[index].lastChange = now
        idByHost[contact.address.banKey] = contact.id
        return true
    }

    /// The node asked us something. That proves nothing about its address, so an unknown one gets no
    /// place. True when it is worth a ping to find out.
    mutating func asked(_ contact: DHTContact, _ now: Duration) -> Bool {
        guard let index = index(contact.id) else { return false }
        if let position = buckets[index].nodes.firstIndex(where: { $0.contact == contact }) {
            buckets[index].nodes[position].lastQuery = now
            // One that we had given up may be back.
            return buckets[index].nodes[position].quality(now) == .bad
        }
        guard idByHost[contact.address.banKey] == nil, !buckets[index].nodes.contains(where: { $0.contact.id == contact.id }) else { return false }
        return buckets[index].nodes.count < Self.bucketSize || buckets[index].nodes.contains { $0.quality(now) != .good }
    }

    /// A question to the node got no answer.
    mutating func failed(_ contact: DHTContact, _ now: Duration) {
        guard let index = index(contact.id), let position = buckets[index].nodes.firstIndex(where: { $0.contact == contact }) else { return }
        buckets[index].nodes[position].failures += 1
        buckets[index].nodes[position].isBeingChecked = false
        let node = buckets[index].nodes[position]
        guard node.quality(now) == .bad else { return }
        let next = buckets[index].spares.lastIndex(where: \.contact.isSecure) ?? buckets[index].spares.indices.last
        if let spare = next.map({ buckets[index].spares.remove(at: $0) }), idByHost[spare.contact.address.banKey] == nil,
           !buckets[index].nodes.contains(where: { $0.contact.id == spare.contact.id }) {
            remove(contact)
            buckets[index].nodes.append(spare)
            idByHost[spare.contact.address.banKey] = spare.contact.id
            buckets[index].lastChange = now
        } else if node.lastResponse == nil {
            remove(contact)
        }
        // Otherwise it keeps its place until someone needs it: when our own connection is down, all
        // nodes look bad at once.
    }

    /// The host at this address turned out to be somebody else.
    mutating func remove(_ contact: DHTContact) {
        guard let index = index(contact.id), let position = buckets[index].nodes.firstIndex(where: { $0.contact == contact }) else { return }
        buckets[index].nodes.remove(at: position)
        idByHost[contact.address.banKey] = nil
    }

    /// For lookups: the closest nodes first. Bad ones only when there is nothing else.
    func seeds(for target: NodeID, count: Int, _ now: Duration) -> [DHTContact] {
        let usable = nodes.filter { $0.quality(now) != .bad }
        return Self.closest(usable.isEmpty ? nodes : usable, to: target, count)
    }

    /// For others: only nodes that have answered us.
    func shared(for target: NodeID, count: Int, with asker: PeerAddress, _ now: Duration) -> [DHTContact] {
        let known = nodes.filter { $0.lastResponse != nil && $0.contact.address != asker && $0.contact.address.maySpread(with: asker) }
        let good = known.filter { $0.quality(now) == .good }
        return Self.closest(good.count >= count ? good : known.filter { $0.quality(now) != .bad }, to: target, count)
    }

    private static func closest(_ nodes: [Node], to target: NodeID, _ count: Int) -> [DHTContact] {
        Array(nodes.map { (distance: $0.contact.id.distance(to: target), contact: $0.contact) }
            .sorted { $0.distance < $1.distance }.prefix(count).map(\.contact))
    }

    /// Nodes to ping now, at most `limit`: those never heard, and the oldest questionable one of each
    /// full bucket that has somebody waiting.
    mutating func checks(_ now: Duration, limit: Int) -> [DHTContact] {
        var result: [DHTContact] = []
        for index in 0..<used {
            let wantsPlace = !buckets[index].spares.isEmpty
            for position in buckets[index].nodes.indices {
                guard result.count < limit else { return result }
                let node = buckets[index].nodes[position]
                guard !node.isBeingChecked, node.quality(now) == .questionable, node.lastResponse == nil || wantsPlace else { continue }
                buckets[index].nodes[position].isBeingChecked = true
                result.append(node.contact)
            }
        }
        return result
    }

    /// The search for our own neighbours says little about the rest of the space: buckets with room
    /// are looked after next.
    mutating func fillBuckets() {
        for index in buckets.indices where buckets[index].nodes.count < Self.bucketSize { buckets[index].wantsNodes = true }
    }

    /// An id to look for in a bucket that has been quiet for 15 minutes, or was marked for filling.
    /// One bucket beyond our nearest neighbour is tried too, because there may be nearer ones that we
    /// have not met; what is deeper still is empty because nobody is there.
    mutating func refreshTarget(_ now: Duration) -> NodeID? {
        guard let deepest = buckets[..<used].lastIndex(where: { !$0.nodes.isEmpty }),
              let index = buckets[...min(deepest + 1, Self.bucketCount - 1)].firstIndex(where: { $0.wantsNodes || now - $0.lastChange >= Self.freshness })
        else { return nil }
        buckets[index].lastChange = now
        buckets[index].wantsNodes = false
        return ownID.random(sharing: index)
    }

    /// Worth keeping for the next launch, best first.
    func saved(limit: Int, _ now: Duration) -> [DHTContact] {
        let heard = nodes.filter { $0.lastResponse != nil }.sorted { ($0.lastResponse ?? .zero) > ($1.lastResponse ?? .zero) }
        return Array((heard.filter { $0.quality(now) == .good } + heard.filter { $0.quality(now) == .questionable }).prefix(limit).map(\.contact))
    }

    /// For tests: nil, or what is wrong.
    var brokenInvariant: String? {
        var hosts: Set<PeerAddress> = []
        for (index, bucket) in buckets.enumerated() {
            if index >= used, !bucket.nodes.isEmpty { return "bucket \(index) is overlooked" }
            if bucket.nodes.count > Self.bucketSize || bucket.spares.count > Self.bucketSize { return "bucket \(index) is overfull" }
            for node in bucket.nodes {
                if self.index(node.contact.id) != index { return "a node is in the wrong bucket" }
                if !hosts.insert(node.contact.address.banKey).inserted { return "a host has two places" }
                if idByHost[node.contact.address.banKey] != node.contact.id { return "the index is out of step" }
            }
            if Set(bucket.nodes.map(\.contact.id)).count != bucket.nodes.count { return "an id has two places" }
        }
        return hosts.count == idByHost.count ? nil : "the index holds hosts that are gone"
    }
}
