import Foundation

/// One iterative search for the nodes closest to a target (spec/13 section 8.1 item 6). Pure: it
/// says whom to ask next and is told what came back.
struct DHTLookup: Sendable {
    /// k: how many of the closest nodes must have answered.
    static let width = 8
    /// alpha: questions on their way at the same time.
    static let parallel = 3
    static let maximumContacted = 100
    /// A node that has not answered by now no longer counts as one of the three on their way, so
    /// that dead nodes do not hold up the search. Its answer is still taken until the question expires.
    static let patience = Duration.seconds(1)
    private static let maximumEntries = 300

    private enum State { case unasked, asked(Duration), answered, failed }

    private struct Entry {
        /// nil for a bootstrap router, whose id nobody told us.
        var id: NodeID?
        var address: PeerAddress
        /// Routers count as closest, so they are asked first.
        var distance: NodeID?
        var state = State.unasked
        var token: Data?
    }

    let target: NodeID
    private var entries: [Entry] = []
    private var hosts: Set<PeerAddress> = []
    private(set) var contacted = 0
    private(set) var answers = 0

    init(target: NodeID, seeds: [DHTContact], routers: [PeerAddress] = []) {
        self.target = target
        for router in routers where hosts.insert(router.banKey).inserted { entries.append(Entry(address: router)) }
        for seed in seeds { add(seed) }
    }

    /// One entry per host: many ids at one address are one node, or a trap.
    mutating func add(_ contact: DHTContact) {
        guard !hosts.contains(contact.address.banKey) else { return }
        let distance = contact.id.distance(to: target)
        let position = entries.firstIndex { $0.distance.map { distance < $0 } ?? false } ?? entries.count
        guard position < Self.maximumEntries else { return }
        hosts.insert(contact.address.banKey)
        entries.insert(Entry(id: contact.id, address: contact.address, distance: distance), at: position)
        if entries.count > Self.maximumEntries, let last = entries.last, case .unasked = last.state {
            hosts.remove(last.address.banKey)
            entries.removeLast()
        }
    }

    /// Whom to ask now.
    mutating func next(_ now: Duration) -> [(id: NodeID?, address: PeerAddress)] {
        var onTheirWay = entries.count { if case .asked(let since) = $0.state { now - since < Self.patience } else { false } }
        var result: [(id: NodeID?, address: PeerAddress)] = []
        while onTheirWay < Self.parallel, contacted < Self.maximumContacted, let index = nextIndex(now) {
            entries[index].state = .asked(now)
            contacted += 1
            onTheirWay += 1
            result.append((entries[index].id, entries[index].address))
        }
        return result
    }

    /// The closest node not asked yet, unless 8 closer ones are answering.
    private func nextIndex(_ now: Duration) -> Int? {
        var closer = 0
        for (index, entry) in entries.enumerated() {
            switch entry.state {
            case .unasked: return index
            case .answered where entry.id != nil: closer += 1
            case .asked(let since) where entry.id != nil && now - since < Self.patience: closer += 1
            default: break
            }
            if closer >= Self.width { return nil }
        }
        return nil
    }

    func isFinished(_ now: Duration) -> Bool {
        var answered = 0
        var isWaiting = false
        for entry in entries {
            switch entry.state {
            case .unasked:
                if contacted < Self.maximumContacted { return false }
            case .asked(let since):
                isWaiting = true
                if now - since < Self.patience { return false }
            case .answered where entry.id != nil:
                answered += 1
                if answered >= Self.width { return true }
            default: break
            }
        }
        return !isWaiting
    }

    mutating func answered(_ address: PeerAddress, token: Data?, _ contacts: [DHTContact]) {
        guard let index = index(address) else { return }
        entries[index].state = .answered
        entries[index].token = token
        answers += 1
        for contact in contacts { add(contact) }
    }

    mutating func failed(_ address: PeerAddress) { if let index = index(address) { entries[index].state = .failed } }

    private func index(_ address: PeerAddress) -> Int? {
        entries.firstIndex { if case .asked = $0.state { $0.address == address } else { false } }
    }

    /// The closest nodes that will accept an announcement.
    var announceTargets: [(contact: DHTContact, token: Data)] {
        Array(entries.compactMap { entry -> (contact: DHTContact, token: Data)? in
            guard case .answered = entry.state, let id = entry.id, let token = entry.token else { return nil }
            return (DHTContact(id: id, address: entry.address), token)
        }.prefix(Self.width))
    }
}
