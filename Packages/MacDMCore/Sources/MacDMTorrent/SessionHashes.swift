import CryptoKit
import Foundation
import MacDMModels

/// What a session does with the hashes of a version 2 or hybrid torrent (spec/13 section 17).
struct HashWork {
    /// A piece that failed its check, while the hashes of its blocks are being fetched.
    struct Doubt {
        var piece: PiecePicker.CompletedPiece
        /// What the blocks that arrived hash to: SHA-256 for the proof, SHA-1 for when there is none.
        var leaves: [Hash32]
        var digests: [Data]
        var deadline: Duration
    }

    /// The metadata of a pure version 2 magnet link while its piece hashes are missing: without them
    /// nothing can be checked, so the download waits.
    var pending: Metainfo?
    var requester = HashRequester()
    /// Verified parts of piece layers, by root and position.
    var parts: [Hash32: [Int: [Hash32]]] = [:]

    var doubts: [Int: Doubt] = [:]
    /// Verified block hashes of pieces that failed, by position, until the piece is right.
    var proven: [Int: [Int: [Hash32]]] = [:]
    /// Blocks proven wrong so far.
    var refuted = 0

    /// Pieces of a hybrid torrent that so far only their SHA-1 value vouches for, with the root of their
    /// tree where it is known.
    var unconfirmed: [Int: Hash32?] = [:]
    /// Roots of pieces that SHA-1 refused while their tree was unknown.
    var unmatched: [Int: Set<Hash32>] = [:]
    /// Files whose two hash sets are being compared.
    var comparing: Set<Hash32> = []

    /// Writes the piece hashes into the stored torrent file.
    var saving: Task<Void, Never>?

    let server = HashServer()
    var queue: [(peer: SourceID, request: HashRequest)] = []
    var isServing = false
    var served: [SourceID: Int] = [:]
    var refused: [SourceID: Int] = [:]
}

extension TorrentSession {
    static let doubtLimit = Duration.seconds(20)
    private static let maximumQueuedHashRequests = 16
    private static let maximumRefusedHashRequests = 1_000
    private static let maximumUnmatched = 8

    /// Peers on a connection of the version 2 swarm.
    private var version2Peers: [SourceID] {
        guard let wire = identity.v2Wire else { return [] }
        return peers.values.filter { $0.isReady && $0.swarm == wire }.map(\.id).sorted()
    }

    /// Whatever is waiting for hashes. Four times a second, and when something has changed.
    func maintainHashes(_ now: Duration) {
        guard !hashWork.requester.isEmpty else { return }
        let able = version2Peers
        let has = { (id: SourceID, piece: Int) in self.peers[id]?.have?[piece] ?? false }
        for (id, request) in hashWork.requester.next(able, now, has: has) { if let peer = peers[id] { send(.hashRequest(request), to: peer) } }
        for (piece, doubt) in hashWork.doubts where now >= doubt.deadline || hashWork.requester.isHopeless(piece: piece, able, now, has: has) {
            abandonDoubt(piece)
        }
    }

    func hashPeerGone(_ id: SourceID) {
        hashWork.requester.gone(id)
        hashWork.queue.removeAll { $0.peer == id }
        hashWork.served[id] = nil
        hashWork.refused[id] = nil
    }

    // MARK: Piece layers

    /// Asks for the piece hashes that a magnet link does not bring.
    func fetchLayers(of metainfo: Metainfo) {
        for file in metainfo.filesWithoutLayer {
            for request in HashRequester.layerRequests(file) { hashWork.requester.add(request, for: .layer(file.root)) }
        }
        maintainHashes(now)
    }

    /// False: the message is not allowed.
    func receivedHashes(_ request: HashRequest, _ data: Data, from peer: Peer) -> Bool {
        guard identity.v2 != nil else { return true }
        guard request.isWellFormed, data.count == request.hashCount * 32 else { return false }
        switch hashWork.requester.answered(request, by: peer.id) {
        case .abusive: return false
        case .ignored: return true
        case .wanted(let purposes):
            guard let target = target(request, purposes) else { return true }
            HashQueue.shared.async { [weak self, id = peer.id] in
                let hashes = Hash32.list(data) ?? []
                let node = request.climb(hashes)
                self?.post { $0.hashesChecked(request, Array(hashes.prefix(request.length)), purposes, isRight: node == target, from: id) }
            }
            return true
        }
    }

    /// The node the hashes must lead to. nil when it is not known any more.
    private func target(_ request: HashRequest, _ purposes: Set<HashRequester.Purpose>) -> Hash32? {
        // Requests for a layer go up to the root, those for blocks to the hash of their piece. No request
        // can be for both: a layer of blocks is never asked for.
        if purposes.contains(where: { if case .layer = $0 { true } else { false } }) { return request.root }
        guard case .blocks(let piece)? = purposes.first else { return nil }
        return (content?.verifier as? MerklePieceVerifier)?.expected(piece)
    }

    private func hashesChecked(_ request: HashRequest, _ hashes: [Hash32], _ purposes: Set<HashRequester.Purpose>, isRight: Bool, from id: SourceID) {
        guard isRight else {
            hashWork.requester.refuse(request, id, now)
            strike(id)
            return maintainHashes(now)
        }
        hashWork.requester.finish(request)
        metadataProgressed()
        for purpose in purposes {
            switch purpose {
            case .layer(let root):
                hashWork.parts[root, default: [:]][request.index] = hashes
                completeLayer(root)
            case .blocks(let piece):
                hashWork.proven[piece, default: [:]][request.index] = hashes
                judge(piece)
            }
        }
        maintainHashes(now)
    }

    func receivedHashReject(_ request: HashRequest, from peer: Peer) -> Bool {
        guard identity.v2 != nil else { return true }
        switch hashWork.requester.answered(request, by: peer.id) {
        case .abusive: return false
        case .ignored: return true
        case .wanted:
            hashWork.requester.refuse(request, peer.id, now)
            maintainHashes(now)
            return true
        }
    }

    private func completeLayer(_ root: Hash32) {
        guard let file = (hashWork.pending ?? content?.metainfo)?.filesWithoutLayer.first(where: { $0.root == root }),
              let parts = hashWork.parts[root], parts.count == HashRequester.layerRequests(file).count
        else { return }
        hashWork.parts[root] = nil
        let layer = Array(parts.sorted { $0.key < $1.key }.flatMap(\.value).prefix(file.pieceCount))
        HashQueue.shared.async { [weak self] in
            // Every part was proven; this finds a tree that has something behind the end of the file.
            let isRight = FileTree.isLayer(layer, of: file)
            self?.post { session in
                guard isRight else {
                    Task { await session.end(.fail(.invalidTorrent("piece layers"))) }
                    return
                }
                session.layerArrived(layer, root)
            }
        }
    }

    private func layerArrived(_ layer: [Hash32], _ root: Hash32) {
        guard isNetworking else { return }
        if var pending = hashWork.pending {
            pending.addLayer(layer, root: root)
            hashWork.pending = pending
            guard pending.filesWithoutLayer.isEmpty, phase == .metadata else { return }
            hashWork.pending = nil
            proceed(with: pending)
        } else {
            // From now on every piece of the file is checked against both.
            content?.addLayer(layer, root: root)
            for (piece, nodes) in hashWork.unmatched {
                guard let expected = (content?.verifier as? MerklePieceVerifier)?.expected(piece) else { continue }
                // Version 2 wants exactly what version 1 refused.
                if nodes.contains(expected) { return hashSetsDisagree(epoch) }
                hashWork.unmatched[piece] = nil
            }
            compareHashSets()
            saveLayers()
        }
    }

    // MARK: Hybrid torrents without piece layers

    // A hybrid torrent from a magnet link must also work when only version 1 peers are there, who
    // cannot send piece hashes. Its pieces are then checked by SHA-1 at first. As soon as the piece
    // hashes arrive, or a file is there in full, the tree is checked as well. The download does not
    // finish before that.

    func confirmLater(_ piece: Int, _ node: Hash32?) {
        guard content?.metainfo.isHybrid == true else { return }
        hashWork.unconfirmed[piece] = .some(node)
    }

    func remember(unmatched node: Hash32, piece: Int, _ epoch: Int) {
        guard epoch == self.epoch, phase == .downloading else { return }
        // The layer may have arrived while the piece was being checked.
        if (content?.verifier as? MerklePieceVerifier)?.expected(piece) == node { return hashSetsDisagree(epoch) }
        guard hashWork.unmatched[piece, default: []].count < Self.maximumUnmatched else { return }
        hashWork.unmatched[piece, default: []].insert(node)
    }

    /// Pieces from an earlier run, whose files still have no piece hashes.
    func findUnconfirmed() {
        hashWork.unconfirmed = [:]
        guard let content, content.metainfo.isHybrid else { return }
        for file in content.metainfo.filesWithoutLayer.flatMap({ content.map?.files(root: $0.root) ?? [] }) {
            for piece in file.firstPiece..<(file.firstPiece + file.pieceCount) where content.picker.verified[piece] { confirmLater(piece, nil) }
        }
    }

    /// Compares what can be compared. False while something is left that `finishDownload` must wait for.
    @discardableResult
    func compareHashSets() -> Bool {
        guard !hashWork.unconfirmed.isEmpty, let content, let map = content.map, let v2 = content.metainfo.v2 else { return hashWork.comparing.isEmpty }
        for root in Set(hashWork.unconfirmed.keys.map { map.file(ofPiece: $0).root }) where !hashWork.comparing.contains(root) {
            for file in map.files(root: root) {
                let range = file.firstPiece..<(file.firstPiece + file.pieceCount)
                let known = v2.layers[root]
                guard range.contains(where: { hashWork.unconfirmed[$0] != nil }), known != nil || range.allSatisfy({ content.picker.verified[$0] })
                else { continue }
                hashWork.comparing.insert(root)
                Task { await self.compare(file, range, known) }
                break
            }
        }
        return hashWork.comparing.isEmpty
    }

    private func compare(_ file: Version2Map.File, _ range: Range<Int>, _ known: [Hash32]?) async {
        guard let content else { return }
        let started = epoch
        let pieces = range.filter { hashWork.unconfirmed[$0] != nil }
        var nodes: [Int: Hash32] = [:]
        for piece in pieces {
            if case .some(.some(let node)) = hashWork.unconfirmed[piece] {
                nodes[piece] = node
                continue
            }
            let data: Data
            do { data = try await content.storage.read(piece: piece, offset: 0, length: content.geometry.size(of: piece)) } catch {
                hashWork.comparing.remove(file.root)
                if epoch == started, !hasStopped { diskFailed(error) }
                return
            }
            nodes[piece] = await HashQueue.run { MerkleTree(MerkleTree.leaves([data]), width: 1 << file.pieceHeight).root }
            guard epoch == started, !hasStopped else {
                hashWork.comparing.remove(file.root)
                return
            }
        }
        let layer = known ?? range.compactMap { nodes[$0] }
        let agrees = known.map { known in pieces.allSatisfy { nodes[$0] == known[$0 - range.lowerBound] } }
        let isRight: Bool = if let agrees { agrees } else { await HashQueue.run { FileTree.isLayer(layer, of: file) } }
        hashWork.comparing.remove(file.root)
        guard epoch == started, !hasStopped else { return }
        guard isRight else { return hashSetsDisagree(started) }
        for piece in pieces { hashWork.unconfirmed[piece] = nil }
        if known == nil {
            self.content?.addLayer(layer, root: file.root)
            hashWork.requester.remove(.layer(file.root))
            hashWork.parts[file.root] = nil
        }
        saveLayers()
        compareHashSets()
        if self.content?.picker.isComplete == true { finishDownload() }
    }

    /// The stored torrent file gets the piece hashes, once nothing depends on them being compared.
    private func saveLayers() {
        guard hashWork.unconfirmed.isEmpty, let metainfo = content?.metainfo else { return }
        // One after the other, so that an older state never replaces a newer one.
        hashWork.saving = Task { [files = services.files, infoHash, before = hashWork.saving] in
            await before?.value
            await HashQueue.run { try? files.saveMetainfo(metainfo.torrentFile(), for: infoHash) }
        }
    }

    func hashSetsDisagree(_ epoch: Int) {
        guard epoch == self.epoch else { return }
        Task { await self.end(.fail(.hybridMismatch)) }
    }

    // MARK: Wrong blocks

    /// The piece is wrong. Finds out which of its blocks are, with the help of any version 2 peer.
    func pieceDoubted(_ completed: PiecePicker.CompletedPiece, _ leaves: [Hash32], _ digests: [Data], _ epoch: Int) {
        guard epoch == self.epoch, phase == .downloading, let content, let map = content.map else { return }
        let piece = completed.piece
        let requests = HashRequester.blockRequests(map.file(ofPiece: piece), piece: piece, blocks: leaves.count)
        guard !requests.isEmpty else { return pieceFailed(completed, digests, epoch) }
        hashWork.doubts[piece] = HashWork.Doubt(piece: completed, leaves: leaves, digests: digests, deadline: now + Self.doubtLimit)
        for request in requests where hashWork.proven[piece]?[request.index] == nil { hashWork.requester.add(request, for: .blocks(piece: piece)) }
        judge(piece)
        maintainHashes(now)
    }

    private func judge(_ piece: Int) {
        guard let doubt = hashWork.doubts[piece], let map = content?.map, let parts = hashWork.proven[piece] else { return }
        let requests = HashRequester.blockRequests(map.file(ofPiece: piece), piece: piece, blocks: doubt.leaves.count)
        let hashes = requests.compactMap { parts[$0.index] }
        guard hashes.count == requests.count else { return }
        hashWork.doubts[piece] = nil
        let wrong = Set(zip(doubt.leaves, hashes.joined()).enumerated().filter { $0.element.0 != $0.element.1 }.map(\.offset))
        guard phase == .downloading, !wrong.isEmpty else { return pieceFailed(doubt.piece, doubt.digests, epoch) }
        hashWork.refuted += wrong.count
        suspects[piece] = nil
        content?.picker.blocksFailed(doubt.piece, wrong: wrong)
        // One strike for each failed piece and sender.
        for id in Set(wrong.map { doubt.piece.suppliers[$0] }) { strike(id) }
        for peer in peers.values where peer.isReady { requestMore(peer) }
    }

    /// Nobody can prove anything: the piece is treated as in a version 1 torrent.
    private func abandonDoubt(_ piece: Int) {
        guard let doubt = hashWork.doubts.removeValue(forKey: piece) else { return }
        hashWork.requester.remove(.blocks(piece: piece))
        pieceFailed(doubt.piece, doubt.digests, epoch)
    }

    /// The piece is right, or everything is checked anew.
    func forgetProof(of piece: Int) { hashWork.proven[piece] = nil }

    func forgetDoubts() {
        for piece in hashWork.doubts.keys { hashWork.requester.remove(.blocks(piece: piece)) }
        hashWork.doubts = [:]
        hashWork.proven = [:]
        hashWork.unconfirmed = [:]
        hashWork.unmatched = [:]
        Task { [server = hashWork.server] in await server.forget() }
    }

    // MARK: Serving

    func receivedHashRequest(_ request: HashRequest, from peer: Peer) -> Bool {
        guard identity.v2 != nil else { return true }
        guard request.isWellFormed, let map = content?.map, hashWork.queue.count(where: { $0.peer == peer.id }) < Self.maximumQueuedHashRequests,
              hashWork.served[peer.id, default: 0] < hashAllowance
        else { return refuse(request, peer) }
        // Counted before the work is done, because that is what is limited.
        hashWork.served[peer.id, default: 0] += HashServer.cost(request, map)
        hashWork.queue.append((peer.id, request))
        serveHashes()
        return true
    }

    /// Everything in all trees twice is enough for anyone.
    private var hashAllowance: Int { Int(min((content?.geometry.totalLength ?? 0) / Int64(PieceGeometry.blockSize) * 4, 1 << 40)) + 8 * HashRequest.maximumLength }

    private func refuse(_ request: HashRequest, _ peer: Peer) -> Bool {
        hashWork.refused[peer.id, default: 0] += 1
        guard hashWork.refused[peer.id, default: 0] <= Self.maximumRefusedHashRequests else { return false }
        send(.hashReject(request), to: peer)
        return true
    }

    private func serveHashes() {
        guard !hashWork.isServing, !hashWork.queue.isEmpty else { return }
        hashWork.isServing = true
        Task {
            while !hashWork.queue.isEmpty, !hasStopped, let content, let map = content.map, let v2 = content.metainfo.v2 {
                let (id, request) = hashWork.queue.removeFirst()
                let source = HashServer.Source(map: map, geometry: content.geometry, layers: v2.layers, verified: content.picker.verified,
                                               storage: content.storage)
                let hashes = await hashWork.server.answer(request, source)
                guard let peer = peers[id], isNetworking else { continue }
                guard let hashes else {
                    if !refuse(request, peer) { disconnect(peer, .violation) }
                    continue
                }
                send(.hashes(request, Hash32.joined(hashes)), to: peer)
                let delay = SessionLimits.delay(limits.upload, hashes.count * 32)
                if delay > .zero { try? await services.time.sleep(delay) }
            }
            hashWork.isServing = false
        }
    }

    // MARK: Swarms

    /// The metadata has shown another info-hash of this torrent: its other swarm is joined too.
    func joinSwarms(of metainfo: Metainfo) throws(EngineError) {
        guard metainfo.infoHash.covers(infoHash) else { throw .invalidTorrent("The torrent has another info-hash.") }
        guard metainfo.infoHash != identity else { return }
        guard services.claimHashes(metainfo.infoHash, job.id) else { throw .jobAlreadyRunning }
        restartSources { identity = metainfo.infoHash }
        announceToNewSwarms()
    }

    /// The hash to name when connecting. Where it is not known which swarm an address belongs to, one is
    /// tried after the other.
    func swarm(for peer: KnownPeer) -> Digest20 {
        let hashes = identity.wireHashes
        if let swarm = peer.swarm, hashes.contains(swarm) { return swarm }
        return peer.triesOtherSwarm ? hashes[hashes.count - 1] : hashes[0]
    }

    /// The hash for our answer to a handshake: a connection of the version 1 swarm is raised to version
    /// 2 when both sides can (BEP 52).
    func answeredSwarm(_ handshake: PeerHandshake) -> Digest20 {
        guard handshake.infoHash == identity.v1, handshake.capabilities.contains(.version2), let v2 = identity.v2Wire else { return handshake.infoHash }
        return v2
    }

    /// Whether a peer may answer a handshake for `asked` with `answer`.
    func isAnswer(_ answer: Digest20, to asked: Digest20?) -> Bool { answer == asked || asked == identity.v1 && answer == identity.v2Wire }
}
