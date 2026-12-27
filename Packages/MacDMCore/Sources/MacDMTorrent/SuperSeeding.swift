import Foundation
import MacDMModels

/// Decides which piece each peer is told of while this Mac has the only complete copy (BEP 16). A peer
/// is shown another one only when somebody else has the last one, which proves that it was passed on.
struct SuperSeeder {
    let pieceCount: Int
    /// What each peer was shown.
    private(set) var shown: [SourceID: Set<Int>] = [:]
    struct Pending: Equatable {
        var piece: Int
        /// Others had the piece already, so all that is left to wait for is that this peer has it too.
        var takesOwnWord: Bool
    }
    /// The last piece a peer was shown, until another peer has it.
    private(set) var pending: [SourceID: Pending] = [:]
    /// Peers that knew of every piece before this began.
    private var informed: Set<SourceID> = []
    /// To how many peers each piece was shown, and how many said that they have it.
    private var shows: [Int]
    private var reports: [Int]
    /// Networks from which somebody said to have everything.
    private var claims: Set<Data> = []
    /// One peer can say what it likes.
    static let claimsNeeded = 2

    init(pieceCount: Int) {
        self.pieceCount = pieceCount
        shows = [Int](repeating: 0, count: pieceCount)
        reports = shows
    }

    func mayRequest(_ piece: Int, _ peer: SourceID) -> Bool { informed.contains(peer) || shown[peer]?.contains(piece) == true }
    func isInformed(_ peer: SourceID) -> Bool { informed.contains(peer) }
    mutating func inform(_ peer: SourceID) { informed.insert(peer) }

    /// `address` says that it has everything. True when enough of them do that are not neighbours.
    mutating func seedClaimed(_ address: PeerAddress) -> Bool {
        // Whoever has one IPv6 address has the whole /64. On this Mac many peers share one address.
        claims.insert(address.isLoopback ? Data(address.description.utf8) : address.isIPv6 ? Data(address.ip.prefix(8)) : Data(address.ip))
        return claims.count >= Self.claimsNeeded
    }

    /// The next piece for this peer: one that nobody was shown and nobody has, if there is such a one.
    mutating func next(for peer: SourceID, _ have: Bitfield) -> Int? {
        guard pending[peer] == nil, !informed.contains(peer) else { return nil }
        let known = shown[peer] ?? []
        var best: Int?
        var ties = 0
        for piece in 0..<pieceCount where !have[piece] && !known.contains(piece) {
            let order = best.map { (shows[piece] + reports[piece]) - (shows[$0] + reports[$0]) } ?? -1
            if order < 0 {
                best = piece
                ties = 1
            } else if order == 0 {
                ties += 1
                if Int.random(in: 0..<ties) == 0 { best = piece }
            }
        }
        guard let best else { return nil }
        shows[best] += 1
        shown[peer, default: []].insert(best)
        pending[peer] = Pending(piece: best, takesOwnWord: reports[best] > 0)
        return best
    }

    /// `peer` has `piece`. Returns those who may be shown another one. `isAlone`: there is nobody the
    /// peer could pass anything on to, so its own word has to do.
    mutating func reported(_ piece: Int, by peer: SourceID, isAlone: Bool) -> [SourceID] {
        reports[piece] += 1
        let ready = pending.filter { $0.value.piece == piece && ($0.key != peer || isAlone || $0.value.takesOwnWord) }.map(\.key)
        for id in ready { pending[id] = nil }
        return ready
    }

    /// The peer has what it was shown, and nobody else is left who could say so. True if it waited.
    mutating func settle(_ peer: SourceID, _ have: Bitfield) -> Bool {
        guard let piece = pending[peer]?.piece, have[piece] else { return false }
        pending[peer] = nil
        return true
    }

    /// What only this peer was shown is as good as never shown, and somebody else gets it.
    mutating func left(_ peer: SourceID, _ have: Bitfield?) {
        informed.remove(peer)
        pending[peer] = nil
        for piece in shown.removeValue(forKey: peer) ?? [] { shows[piece] -= 1 }
        for piece in have?.indexes ?? [] where reports[piece] > 0 { reports[piece] -= 1 }
    }
}

extension TorrentSession {
    /// Called whenever something it depends on has changed: the option, the phase, or who is a seed.
    /// `isEarly`: nobody has been told anything yet.
    func updateSuperSeeding(isEarly: Bool = false) {
        let isWanted = options.superSeeding && phase == .seeding && content != nil
        if isWanted, superSeeder == nil, let content {
            var seeder = SuperSeeder(pieceCount: content.geometry.pieceCount)
            // They were told while we were downloading, and that cannot be taken back.
            if !isEarly { for peer in peers.values where peer.isReady { seeder.inform(peer.id) } }
            superSeeder = seeder
        } else if !isWanted, let seeder = superSeeder {
            superSeeder = nil
            guard phase == .seeding, let content else { return }
            for peer in peers.values where peer.isReady && !seeder.isInformed(peer.id) {
                let known = seeder.shown[peer.id] ?? []
                for piece in content.picker.verified.indexes where !known.contains(piece) { send(.have(piece), to: peer) }
            }
        }
    }

    /// When others have everything there is no reason to be stingy any more.
    func seedAppeared(_ peer: Peer) {
        guard options.superSeeding, phase == .seeding, superSeeder?.seedClaimed(peer.stream.remote) == true else { return }
        options.superSeeding = false
        updateSuperSeeding()
        emit(.metadata(state()))
    }

    func showNextPiece(to peer: Peer) {
        guard peer.isReady, let have = peer.have, let piece = superSeeder?.next(for: peer.id, have) else { return }
        send(.have(piece), to: peer)
    }

    /// `piece` is new to this peer.
    func peerGained(_ piece: Int, _ peer: Peer) {
        guard superSeeder != nil else { return }
        for id in superSeeder?.reported(piece, by: peer.id, isAlone: onlyLeecher != nil) ?? [] {
            if let peer = peers[id] { showNextPiece(to: peer) }
        }
    }

    /// What the peer had when it connected.
    func peerBegan(_ peer: Peer) {
        guard superSeeder != nil, let have = peer.have else { return }
        for piece in have.indexes { peerGained(piece, peer) }
        if superSeeder?.settle(peer.id, have) == true { showNextPiece(to: peer) }
    }

    func superSeedingPeerLeft(_ peer: Peer) {
        guard superSeeder != nil else { return }
        superSeeder?.left(peer.id, peer.have)
        if let last = onlyLeecher, let have = last.have, superSeeder?.settle(last.id, have) == true { showNextPiece(to: last) }
    }

    /// There is nobody it could pass anything on to.
    private var onlyLeecher: Peer? {
        let leechers = peers.values.filter { $0.isReady && !$0.isSeed }
        return leechers.count == 1 ? leechers[0] : nil
    }
}
