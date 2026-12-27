import Foundation

/// What one connection knows because both sides speak the fast extension (BEP 6).
struct FastState {
    static let maximumSuggested = 32
    /// Far more than anybody grants.
    static let maximumAllowed = 1_000
    /// A piece whose request was rejected is asked of others first.
    static let refusalPause = Duration.seconds(10)

    // What it lets us do.
    /// Pieces it gives us while it chokes us.
    var allowed: Set<Int> = []
    /// Pieces it would like to send us, the latest last.
    var suggested: [Int] = []
    /// Until when not to ask for a piece again.
    var refused: [Int: Duration] = [:]
    /// Said before the metadata was known.
    var earlyAll = false

    // What we let it do.
    /// Every piece it may have while choked, by its address. nil: not computed yet.
    var entitled: [Int]?
    /// Those it has been told of, and how many more bytes of each it gets that way.
    var granted: [Int: Int] = [:]
}

// `have all`, `have none`, `suggest`, `reject` and `allowed fast` (BEP 6, spec/13 section 20.2).
// MacDM never sends `suggest`: it reads pieces from the disk as they are asked for, so none is
// cheaper to send than another.
extension TorrentSession {
    /// The first message of a connection: what we have.
    func sendPieces(to peer: Peer) {
        // While each piece is shown to one peer at a time, the first one follows as `have`.
        let verified = superSeeder == nil ? content?.picker.verified : nil
        guard peer.fast != nil else {
            if let verified, verified.setCount > 0 { send(.bitfield(verified.data), to: peer) }
            return
        }
        if let verified, verified.count > 0, verified.isComplete { send(.haveAll, to: peer) }
        else if let verified, verified.setCount > 0 { send(.bitfield(verified.data), to: peer) }
        else { send(.haveNone, to: peer) }
    }

    // MARK: Being choked

    /// The pieces to ask this peer for now. nil: none.
    func requestable(of peer: Peer) -> Bitfield? {
        guard var have = peer.have else { return nil }
        guard var fast = peer.fast else { return peer.isChoking ? nil : have }
        if peer.isChoking {
            guard !fast.allowed.isEmpty else { return nil }
            var allowed = Bitfield(count: have.count)
            for piece in fast.allowed where have[piece] { allowed[piece] = true }
            have = allowed
        }
        if !fast.refused.isEmpty {
            let now = now
            fast.refused = fast.refused.filter { $0.value > now }
            peer.fast = fast
            for piece in fast.refused.keys { have[piece] = false }
        }
        return have
    }

    /// False: not allowed.
    func receivedHaveAll(_ hasAll: Bool, from peer: Peer) -> Bool {
        guard peer.fast != nil, peer.mayStillSendBitfield else { return false }
        peer.mayStillSendBitfield = false
        guard let content else {
            peer.fast?.earlyAll = hasAll
            return true
        }
        guard peer.have?.setCount == 0 else { return false }
        peer.have = Bitfield(count: content.geometry.pieceCount, filled: hasAll)
        gainedPieces(peer)
        return true
    }

    func receivedReject(_ block: BlockRequest, from peer: Peer) -> Bool {
        guard peer.fast != nil, let content, content.geometry.isValid(block.piece) else { return false }
        guard peer.requests.removeValue(forKey: block) != nil else {
            // The answer to a `cancel`, or to a request given up after a while.
            guard peer.dropped.remove(block) == nil else { return true }
            peer.unsolicited += 1
            return peer.unsolicited <= Self.maximumUnsolicited
        }
        peer.fast?.refused[block.piece] = now + FastState.refusalPause
        if self.content?.picker.reject(block, of: peer.id) == true {
            for other in Array(peer.requests.keys) where other.piece == block.piece { peer.drop(other) }
        }
        hasReleasedBlocks = true
        return true
    }

    func receivedAllowedFast(_ piece: Int, from peer: Peer) -> Bool {
        guard let fast = peer.fast, content?.geometry.isValid(piece) != false else { return false }
        if fast.allowed.count < FastState.maximumAllowed { peer.fast?.allowed.insert(piece) }
        return true
    }

    func receivedSuggestion(_ piece: Int, from peer: Peer) -> Bool {
        guard var fast = peer.fast, content?.geometry.isValid(piece) != false else { return false }
        fast.suggested.removeAll { $0 == piece }
        fast.suggested.append(piece)
        if fast.suggested.count > FastState.maximumSuggested { fast.suggested.removeFirst() }
        peer.fast = fast
        return true
    }

    // MARK: Choking

    /// Tells a peer that has next to nothing which pieces it may have while choked. `new`: we have
    /// just got this one.
    func grantFastPieces(to peer: Peer, new: Int? = nil) {
        guard superSeeder == nil, var fast = peer.fast, let content, let have = peer.have, have.setCount < AllowedFast.count, let hash = peer.swarm else { return }
        let entitled = fast.entitled ?? AllowedFast.pieces(for: peer.stream.remote, infoHash: hash, pieceCount: content.geometry.pieceCount)
        fast.entitled = entitled
        for piece in entitled where new == nil || piece == new {
            guard content.picker.verified[piece], !have[piece], fast.granted[piece] == nil else { continue }
            // Twice the piece: some requests are repeated.
            fast.granted[piece] = 2 * content.geometry.servableSize(of: piece)
            send(.allowedFast(piece), to: peer)
        }
        peer.fast = fast
    }

    /// Whether this block may go out although the peer is choked. Counts it.
    func spendGrant(_ block: BlockRequest, of peer: Peer) -> Bool {
        guard let left = peer.fast?.granted[block.piece], left >= block.length else { return false }
        peer.fast?.granted[block.piece] = left - block.length
        return true
    }

    /// The request will not be served.
    func reject(_ block: BlockRequest, of peer: Peer) { if peer.fast != nil { send(.reject(block), to: peer) } }

    /// After `choke`: everything still queued is answered, except what it may have anyway.
    func rejectQueued(of peer: Peer) {
        guard let fast = peer.fast else { return peer.uploads = [] }
        let kept = peer.uploads.filter { fast.granted[$0.piece] != nil }
        for block in peer.uploads where fast.granted[block.piece] == nil { reject(block, of: peer) }
        peer.uploads = kept
    }
}
