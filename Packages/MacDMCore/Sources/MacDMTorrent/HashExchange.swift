import Foundation

/// Which hashes are being asked for, and of whom (BEP 52 messages 21 to 23). Pure: it is told the
/// time, and the session sends what it returns. One request goes to one peer at a time; a peer that
/// rejects it, stays silent, or lies is passed over and the next one is asked.
struct HashRequester {
    enum Purpose: Hashable, Sendable {
        /// Part of the piece hashes of the files with this root.
        case layer(Hash32)
        /// The block hashes of a piece that failed.
        case blocks(piece: Int)
    }

    static let maximumPerPeer = 4
    static let timeout = Duration.seconds(15)
    /// A peer that did not answer a request may be asked for the same again after this long.
    static let pause = Duration.seconds(60)
    private static let maximumUnsolicited = 100
    private static let maximumRemembered = 1_000

    private struct Want {
        var purposes: Set<Purpose>
        var asked: (peer: SourceID, at: Duration)?
        var refused: [SourceID: Duration] = [:]
    }

    private var wants: [HashRequest: Want] = [:]
    /// Oldest first.
    private var order: [HashRequest] = []
    /// Asked once: an answer that comes late is no offence.
    private var late: [SourceID: Set<HashRequest>] = [:]
    private var unsolicited: [SourceID: Int] = [:]

    var isEmpty: Bool { wants.isEmpty }
    var count: Int { wants.count }

    mutating func add(_ request: HashRequest, for purpose: Purpose) {
        if wants[request] == nil { order.append(request) }
        wants[request, default: Want(purposes: [])].purposes.insert(purpose)
    }

    /// No longer needed for this purpose.
    mutating func remove(_ purpose: Purpose) {
        for request in order {
            wants[request]?.purposes.remove(purpose)
            if wants[request]?.purposes.isEmpty == true { finish(request) }
        }
    }

    /// The request was answered, and the answer was right.
    mutating func finish(_ request: HashRequest) {
        if let asked = wants[request]?.asked { remember(request, asked.peer) }
        wants[request] = nil
        order.removeAll { $0 == request }
    }

    private mutating func remember(_ request: HashRequest, _ peer: SourceID) {
        if late[peer, default: []].count >= Self.maximumRemembered { late[peer] = [] }
        late[peer, default: []].insert(request)
    }

    /// What to send now. `peers`: those that can be asked. `has`: whether a peer has a piece.
    mutating func next(_ peers: [SourceID], _ now: Duration, has: (SourceID, Int) -> Bool) -> [(peer: SourceID, request: HashRequest)] {
        guard !wants.isEmpty else { return [] }
        for (request, want) in wants { if let asked = want.asked, now - asked.at >= Self.timeout { refuse(request, asked.peer, now) } }
        var load: [SourceID: Int] = [:]
        for want in wants.values { if let asked = want.asked { load[asked.peer, default: 0] += 1 } }
        var result: [(SourceID, HashRequest)] = []
        for request in order where wants[request]?.asked == nil {
            guard let want = wants[request] else { continue }
            let usable = peers.filter { load[$0, default: 0] < Self.maximumPerPeer && Self.canAsk($0, want, now, has) }
            guard let peer = usable.min(by: { (load[$0, default: 0], $0) < (load[$1, default: 0], $1) }) else { continue }
            wants[request]?.asked = (peer, now)
            load[peer, default: 0] += 1
            result.append((peer, request))
        }
        return result
    }

    private static func canAsk(_ peer: SourceID, _ want: Want, _ now: Duration, _ has: (SourceID, Int) -> Bool) -> Bool {
        guard want.refused[peer].map({ now >= $0 }) ?? true else { return false }
        return want.purposes.allSatisfy { if case .blocks(let piece) = $0 { has(peer, piece) } else { true } }
    }

    /// Nobody is being asked for the block hashes of this piece, and nobody could be.
    func isHopeless(piece: Int, _ peers: [SourceID], _ now: Duration, has: (SourceID, Int) -> Bool) -> Bool {
        wants.values.contains { want in
            want.purposes.contains(.blocks(piece: piece)) && want.asked == nil && !peers.contains { Self.canAsk($0, want, now, has) }
        }
    }

    enum Answer: Equatable {
        case wanted(Set<Purpose>)
        /// Came too late, or was never asked for.
        case ignored
        /// Never asked for, and too often.
        case abusive
    }

    /// Hashes have arrived. They are not checked yet: `finish` or `refuse` follows.
    mutating func answered(_ request: HashRequest, by peer: SourceID) -> Answer {
        if let want = wants[request], want.asked?.peer == peer { return .wanted(want.purposes) }
        if late[peer]?.remove(request) != nil { return .ignored }
        unsolicited[peer, default: 0] += 1
        return unsolicited[peer, default: 0] > Self.maximumUnsolicited ? .abusive : .ignored
    }

    /// The peer rejected the request, did not answer, or answered wrongly.
    mutating func refuse(_ request: HashRequest, _ peer: SourceID, _ now: Duration) {
        guard wants[request]?.asked?.peer == peer else { return }
        wants[request]?.asked = nil
        wants[request]?.refused[peer] = now + Self.pause
        remember(request, peer)
    }

    mutating func gone(_ peer: SourceID) {
        late[peer] = nil
        unsolicited[peer] = nil
        for request in order {
            wants[request]?.refused[peer] = nil
            if wants[request]?.asked?.peer == peer { wants[request]?.asked = nil }
        }
    }

    // MARK: Requests

    /// Everything needed for the piece hashes of a file, proven up to its root.
    static func layerRequests(_ file: Version2Map.File) -> [HashRequest] {
        guard file.hasLayer else { return [] }
        let above = file.height - file.pieceHeight
        let length = min(HashRequest.maximumLength, 1 << above)
        return stride(from: 0, to: file.pieceCount, by: length).map {
            HashRequest(root: file.root, baseLayer: file.pieceHeight, index: $0, length: length, proofLayers: above - 1)
        }
    }

    /// The block hashes of one piece, proven up to the hash of the piece. Empty for a piece of one block.
    static func blockRequests(_ file: Version2Map.File, piece: Int, blocks: Int) -> [HashRequest] {
        guard file.pieceHeight > 0 else { return [] }
        let first = (piece - file.firstPiece) << file.pieceHeight
        let length = min(HashRequest.maximumLength, 1 << file.pieceHeight)
        return stride(from: 0, to: blocks, by: length).map {
            HashRequest(root: file.root, baseLayer: 0, index: first + $0, length: length, proofLayers: file.pieceHeight - 1)
        }
    }
}

/// Answers hash requests of peers from the piece hashes and, for the blocks, from the files. Requests
/// are handled one after the other. What was used last is kept.
actor HashServer {
    struct Source: Sendable {
        var map: Version2Map
        var geometry: PieceGeometry
        var layers: [Hash32: [Hash32]]
        var verified: Bitfield
        var storage: TorrentStorage
    }

    private static let maximumPieces = 32
    private static let readSize = 1 << 20

    /// Trees over the blocks of a piece.
    private var pieces: [Int: (tree: MerkleTree, use: Int)] = [:]
    /// The tree over the piece hashes of the file asked about last: at most 20 MiB.
    private var upper: (root: Hash32, tree: MerkleTree)?
    private var counter = 0

    /// nil: rejected.
    func answer(_ request: HashRequest, _ source: Source) async -> [Hash32]? {
        for file in source.map.files(root: request.root) where request.fits(height: file.height) && Self.isServed(request, file) {
            if let hashes = await hashes(request, file, source) { return hashes }
        }
        return nil
    }

    /// Hashes of blocks, of pieces, and above. Those in between are not required by BEP 52, and one
    /// request for them could make us read hundreds of pieces.
    private static func isServed(_ request: HashRequest, _ file: Version2Map.File) -> Bool {
        request.baseLayer == 0 || request.baseLayer >= file.pieceHeight
    }

    /// What a request is counted as: the hashes sent, or the blocks read for them, if those are more.
    static func cost(_ request: HashRequest, _ map: Version2Map) -> Int {
        guard request.baseLayer == 0, let height = map.files(root: request.root).map(\.pieceHeight).max() else { return request.hashCount }
        return max(request.hashCount, max(request.length >> height, 1) << height)
    }

    private func hashes(_ request: HashRequest, _ file: Version2Map.File, _ source: Source) async -> [Hash32]? {
        let places = (0..<request.length).map { (layer: request.baseLayer, index: request.index + $0) } + request.uncles
        var trees: [Int: MerkleTree] = [:]
        var above: MerkleTree?
        // First find out whether everything is there: reading is expensive.
        var needed: Set<Int> = []
        for place in places {
            if place.layer < file.pieceHeight {
                let piece = place.index >> (file.pieceHeight - place.layer)
                if piece < file.pieceCount { needed.insert(file.firstPiece + piece) }
            } else if above == nil {
                guard let tree = await upperTree(file, source) else { return nil }
                above = tree
            }
        }
        guard needed.allSatisfy({ source.verified[$0] }) else { return nil }
        for piece in needed.sorted() {
            guard let tree = await pieceTree(piece, file, source) else { return nil }
            trees[piece] = tree
        }
        return places.map { place in
            guard place.layer < file.pieceHeight else { return above?.node(layer: place.layer - file.pieceHeight, place.index) ?? .zero }
            let piece = place.index >> (file.pieceHeight - place.layer)
            let first = piece << (file.pieceHeight - place.layer)
            return trees[file.firstPiece + piece]?.node(layer: place.layer, place.index - first) ?? MerkleTree.paddingHashes[place.layer]
        }
    }

    private func upperTree(_ file: Version2Map.File, _ source: Source) async -> MerkleTree? {
        if let upper, upper.root == file.root { return upper.tree }
        guard let layer = source.layers[file.root] else { return nil }
        let tree = await HashQueue.run { MerkleTree(layer, base: file.pieceHeight) }
        upper = (file.root, tree)
        return tree
    }

    private func pieceTree(_ piece: Int, _ file: Version2Map.File, _ source: Source) async -> MerkleTree? {
        counter += 1
        if let known = pieces[piece] {
            pieces[piece]?.use = counter
            return known.tree
        }
        let size = source.geometry.size(of: piece)
        var leaves: [Hash32] = []
        for offset in stride(from: 0, to: size, by: Self.readSize) {
            guard let data = try? await source.storage.read(piece: piece, offset: offset, length: min(Self.readSize, size - offset)) else { return nil }
            leaves += await HashQueue.run { MerkleTree.leaves([data]) }
        }
        let tree = await HashQueue.run { [leaves] in MerkleTree(leaves, width: 1 << file.pieceHeight) }
        if pieces.count >= Self.maximumPieces, let oldest = pieces.min(by: { $0.value.use < $1.value.use })?.key { pieces[oldest] = nil }
        pieces[piece] = (tree, counter)
        return tree
    }

    /// The files are checked again: they may have changed.
    func forget() { pieces = [:] }
}
