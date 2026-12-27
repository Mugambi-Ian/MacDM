import CryptoKit
import Foundation
import MacDMModels

/// A block of a piece that failed its check, and who sent it.
enum BlockSource: Sendable, Hashable {
    case peer(PeerIdentity)
    case webSeed(SourceID)
}

struct Suspect: Sendable {
    var source: BlockSource
    var block: Int
    var digest: Data
}

enum DisconnectReason {
    /// Closed by the other side, timed out, or could not be reached.
    case failed
    /// Sent something the protocol does not allow.
    case violation
    case banned
    case duplicate
    case myself
    /// Nothing left to exchange, or no room.
    case useless
}

// Connections and messages (spec/13 section 6). Everything a peer sends is checked before use.
extension TorrentSession {
    static let handshakeTimeout = Duration.seconds(10)
    /// Only a backstop: `PeerDialer` limits each of its steps, and there can be four of 10 seconds,
    /// and `RacingStream` makes one transport wait for the other.
    static let connectTimeout = Duration.seconds(60)
    static let keepAliveInterval = Duration.seconds(120)
    static let silenceLimit = Duration.seconds(240)
    static let blockTimeout = Duration.seconds(60)
    static let largestServedBlock = 128 * 1024
    private static let readSize = 256 * 1024
    /// Data per peer between disk and network.
    private static let uploadWindow = 512 * 1024
    private static let maximumUnsent = 4 * 1024 * 1024
    private static let maximumUploadQueue = 1_000
    static let maximumUnsolicited = 500

    // MARK: Addresses

    /// `swarm`: the hash under which they were found, where that is known.
    func addPeers(_ addresses: [PeerAddress], _ origin: PeerOrigin, swarm: Digest20? = nil) {
        let maximum = [.dht, .exchange].contains(origin) ? KnownPeer.maximumFromStrangers : KnownPeer.maximum
        if origin == .local {
            // Tried first from now on, also when it was known already.
            for address in addresses where known[address] != nil {
                known[address]?.origin = .local
                if known[address]?.failures ?? 0 > 0 { known[address]?.nextAttempt = .zero }
            }
        }
        for address in addresses where known.count < maximum {
            if let swarm, known[address] != nil, known[address]?.swarm == nil { known[address]?.swarm = swarm }
            guard address.port != 0, known[address] == nil, !selfAddresses.contains(address), !services.bans.contains(address.banKey) else { continue }
            known[address] = KnownPeer(origin: origin, swarm: swarm)
        }
    }

    /// The owner knows of a peer. It is tried now, or as soon as there is room.
    func addPeer(_ address: PeerAddress) throws(PeerCommandError) {
        guard !isStopping, phase != .draining else { throw .notActive }
        guard !isPrivate, job.torrent?.isPrivate != true else { throw .isPrivate }
        guard !selfAddresses.contains(address) else { throw .invalidAddress }
        if known[address] == nil {
            if known.count >= KnownPeer.maximum, let idle = known.first(where: { $0.value.connection == nil })?.key { known[idle] = nil }
            known[address] = KnownPeer(origin: .owner)
        }
        known[address]?.nextAttempt = .zero
        connectMore(now)
    }

    func connectMore(_ now: Duration) {
        guard isNetworking, phase != .finishing, peers.count < limits.maximumPeers, services.judgesPeers() else { return }
        let ready = known.filter { address, peer in
            peer.connection == nil && peer.nextAttempt <= now && !((peer.isSeed || peer.hints.contains(.isSeed)) && isComplete) && !services.bans.contains(address.banKey)
        }
        for address in order(ready) {
            guard peers.count < limits.maximumPeers, services.budget.beginOutgoing() else { return }
            connect(to: address, by: known[address]?.hints.contains(.supportsUTP) == true ? .utpFirst : .together)
        }
    }

    /// Neighbours on the local network first, then those that worked before, and then by the priority on
    /// which both sides agree (BEP 40), or at random where that is unknown.
    func order(_ ready: [PeerAddress: KnownPeer]) -> [PeerAddress] {
        let port = services.port().announced
        return ready.map { address, peer in
            (address: address, group: peer.origin == .owner ? 3 : peer.origin == .local ? 2 : peer.hasConnected ? 1 : 0,
             priority: services.external.priority(of: address, port: port) ?? UInt32.random(in: .min ... .max))
        }.sorted { ($0.group, $0.priority) > ($1.group, $1.priority) }.map(\.address)
    }

    /// The caller has taken a place in the budget.
    private func connect(to address: PeerAddress, by way: DialingWay) {
        let swarm = known[address].map(swarm(for:)) ?? identity.wireHashes[0]
        guard let stream = services.dialer.stream(to: address, torrent: swarm, greeting: greeting(swarm), by: way) else {
            services.budget.outgoingSettled()
            services.budget.end()
            known[address] = nil
            return
        }
        let peer = addPeer(stream, isIncoming: false)
        peer.isPunched = way == .onlyUTP
        peer.swarm = swarm
        known[address]?.connection = peer.id
        stream.open { [weak self, id = peer.id] error in self?.post { $0.opened(id, error == nil) } }
    }

    /// Called through `ExtensionHost`: both sides of a hole punch call each other at the same moment.
    /// False when that is not possible or there is a connection already.
    func punch(to address: PeerAddress) -> Bool {
        guard isNetworking, phase != .finishing, peers.count < limits.maximumPeers, services.judgesPeers(), !selfAddresses.contains(address), !services.bans.contains(address.banKey),
              known[address]?.connection == nil, !peers.values.contains(where: { $0.stream.remote == address || $0.listenAddress == address })
        else { return false }
        addPeers([address], .exchange)
        guard known[address] != nil, services.budget.beginOutgoing() else { return false }
        connect(to: address, by: .onlyUTP)
        return known[address]?.connection != nil
    }

    private func addPeer(_ stream: any ByteStream, isIncoming: Bool) -> Peer {
        nextSourceID += 1
        let peer = Peer(id: nextSourceID, stream: stream, isIncoming: isIncoming, now: now)
        peers[peer.id] = peer
        return peer
    }

    private func opened(_ id: SourceID, _ isOpen: Bool) {
        // A peer that is gone has settled its attempt when it was disconnected.
        guard let peer = peers[id], peer.state == .connecting else { return }
        guard isOpen else { return disconnect(peer, .failed) }
        services.budget.outgoingSettled()
        // Our handshake went out with the encryption handshake.
        peer.state = .handshaking
        peer.since = now
        peer.lastSent = now
        peer.stream.read(minimum: PeerHandshake.length, maximum: PeerHandshake.length) { [weak self] data, _ in
            self?.post { session in
                guard let peer = session.peers[id] else { return }
                guard let handshake = PeerHandshake(data), session.isAnswer(handshake.infoHash, to: peer.swarm) else {
                    return session.disconnect(peer, .violation)
                }
                session.shookHands(peer, handshake)
            }
        }
    }

    /// An incoming connection whose handshake names this torrent.
    func adopt(_ stream: any ByteStream, _ handshake: PeerHandshake) {
        guard isNetworking, peers.count < limits.maximumPeers, !services.bans.contains(stream.remote.banKey), services.budget.beginIncoming()
        else { return stream.close() }
        let peer = addPeer(stream, isIncoming: true)
        let swarm = answeredSwarm(handshake)
        write(greeting(swarm), to: peer)
        shookHands(peer, PeerHandshake(capabilities: handshake.capabilities, infoHash: swarm, peerID: handshake.peerID))
    }

    private func greeting(_ hash: Digest20) -> Data { PeerHandshake(capabilities: offeredCapabilities, infoHash: hash, peerID: peerID).encoded }

    private func shookHands(_ peer: Peer, _ handshake: PeerHandshake) {
        guard handshake.peerID != peerID else { return disconnect(peer, .myself) }
        if let other = peers.values.first(where: { $0.id != peer.id && $0.isReady && $0.peerID == handshake.peerID }) {
            // Both sides may have connected at the same moment. Both must drop the same connection:
            // the one opened by the side with the lower id.
            let mineWins = handshake.peerID.bytes.lexicographicallyPrecedes(peerID.bytes)
            let keepsNew = other.isIncoming != peer.isIncoming && peer.isIncoming != mineWins
            guard keepsNew else { return disconnect(peer, .duplicate) }
            // Anybody can say any id, so from another address it does not end a connection that works.
            if other.stream.remote.ip == peer.stream.remote.ip { disconnect(other, .duplicate) }
        }
        peer.peerID = handshake.peerID
        peer.swarm = handshake.infoHash
        peer.capabilities = handshake.capabilities
        if capabilities.contains(.fast), peer.capabilities.contains(.fast) { peer.fast = FastState() }
        peer.state = .ready
        peer.lastReceived = now
        if let address = peer.listenAddress {
            known[address]?.hasConnected = true
            known[address]?.failures = 0
            known[address]?.swarm = peer.swarm
        }
        identities[peer.id] = peer.identity
        if identities.count > 4_000, let oldest = identities.keys.min() { identities[oldest] = nil }

        if let content { peer.have = Bitfield(count: content.geometry.pieceCount) }
        sendPieces(to: peer)
        if capabilities.contains(.extensionProtocol), peer.capabilities.contains(.extensionProtocol) { sendExtensionHandshake(peer) }
        if peer.capabilities.contains(.dht), !isPrivate, let port = nodePort {
            send(.port(services.port().mapped ?? port), to: peer)
        }
        // Before the first block: a peer whose data contradicts the hashes is soon gone.
        maintainHashes(now)
        showNextPiece(to: peer)
        read(peer)
    }

    /// The port of our DHT node while it runs.
    private var nodePort: UInt16? { services.peerSources.lazy.compactMap(\.nodePort).first }

    /// The DHT bit only where the DHT is used.
    private var offeredCapabilities: PeerCapabilities {
        var offered = capabilities
        if isPrivate || nodePort == nil { offered.remove(.dht) }
        if identity.v2 == nil { offered.remove(.version2) }
        return offered
    }

    /// The metadata has arrived: what the peer said before can be understood now.
    func adoptEarlyState(of peer: Peer) {
        guard peer.have == nil, let content else { return }
        let count = content.geometry.pieceCount
        var have = Bitfield(count: count, filled: peer.fast?.earlyAll ?? false)
        if let allowed = peer.fast?.allowed { peer.fast?.allowed = allowed.filter(content.geometry.isValid) }
        if let suggested = peer.fast?.suggested { peer.fast?.suggested = suggested.filter(content.geometry.isValid) }
        if let bits = peer.earlyBitfield {
            guard let field = Bitfield(count: count, wire: bits) else { return disconnect(peer, .violation) }
            have = field
        }
        for piece in peer.earlyHaves {
            guard content.geometry.isValid(piece) else { return disconnect(peer, .violation) }
            have[piece] = true
        }
        peer.earlyBitfield = nil
        peer.earlyHaves = []
        peer.have = have
        gainedPieces(peer)
        // Says that we have the metadata too now, for others who still look for it.
        if capabilities.contains(.extensionProtocol), peer.capabilities.contains(.extensionProtocol) { sendExtensionHandshake(peer) }
    }

    // MARK: Leaving

    func disconnect(_ peer: Peer, _ reason: DisconnectReason) {
        guard peers.removeValue(forKey: peer.id) != nil else { return }
        let wasReady = peer.isReady
        if peer.state == .connecting { services.budget.outgoingSettled() }
        services.budget.end()
        peer.state = .closing
        peer.stream.close()
        if let have = peer.have { content?.picker.removeSource(peer.id, have) }
        hashPeerGone(peer.id)
        superSeedingPeerLeft(peer)
        if peer.handshake != nil, let host { for handler in handlers { handler.peerGone(peer.id, host) } }

        for address in Set([peer.stream.remote, peer.listenAddress].compactMap { $0 }) where known[address]?.connection == peer.id {
            switch reason {
            case .myself:
                selfAddresses.insert(address)
                known[address] = nil
            case .banned: known[address] = nil
            case .failed where wasReady, .useless, .duplicate: known[address]?.ended(now)
            case .failed, .violation:
                if !wasReady, !peer.isIncoming, identity.wireHashes.count > 1, known[address]?.swarm == nil, known[address]?.triesOtherSwarm == false {
                    // It may know this torrent only by its other hash.
                    known[address]?.connection = nil
                    known[address]?.triesOtherSwarm = true
                } else {
                    known[address]?.triesOtherSwarm = false
                    known[address]?.failed(now)
                }
            }
        }
        if reason == .failed, !wasReady, !peer.isIncoming, !peer.isPunched, let host {
            for handler in handlers { handler.connectionFailed(to: peer.stream.remote, host) }
        }
    }

    func disconnectAll() {
        for peer in Array(peers.values) { disconnect(peer, .useless) }
        stopWebSeeds()
    }

    /// The peer sent wrong data. Counted by address, so that reconnecting does not clear it.
    private func strike(_ source: PeerIdentity) {
        let key = source.address.banKey
        strikes[key, default: 0] += 1
        guard strikes[key, default: 0] >= Self.maximumStrikes else { return }
        services.bans.insert(key)
        expel(key)
    }

    /// It is banned.
    func expel(_ key: PeerAddress) {
        for peer in Array(peers.values) where peer.identity.address == key || peer.stream.remote.banKey == key { disconnect(peer, .banned) }
        for address in known.keys where address.banKey == key { known[address] = nil }
    }

    /// The owner lets it in again.
    func forgive(_ key: PeerAddress) { strikes[key] = nil }

    /// The blocklist has changed.
    func dropPeers(unless isAllowed: (PeerAddress) -> Bool, forgetsThem: Bool = true) {
        for peer in Array(peers.values) where !isAllowed(peer.stream.remote) { disconnect(peer, .useless) }
        guard forgetsThem else { return }
        for address in Array(known.keys) where !isAllowed(address) { known[address] = nil }
    }

    /// Everything goes another way from now on, and the trackers must hear of us from there.
    func proxyChanged() {
        guard isNetworking else { return }
        disconnectAll()
        changeIdentity()
        for address in known.keys { known[address]?.nextAttempt = .zero }
        reannounce()
    }

    func strike(_ source: BlockSource) {
        switch source {
        case .peer(let peer): strike(peer)
        case .webSeed(let id): strikeWebSeed(id)
        }
    }

    /// Also after it has left.
    private func blockSource(_ id: SourceID) -> BlockSource? { id < 0 ? .webSeed(id) : (peers[id]?.identity ?? identities[id]).map { .peer($0) } }

    func strike(_ id: SourceID) { if let source = blockSource(id) { strike(source) } }

    /// Timeouts and rates, four times a second.
    func maintainPeers(_ now: Duration) {
        for peer in Array(peers.values) {
            peer.download.update(now: now)
            peer.upload.update(now: now)
            guard peer.isReady else {
                if now - peer.since >= (peer.state == .connecting ? Self.connectTimeout : Self.handshakeTimeout) { disconnect(peer, .failed) }
                continue
            }
            // While we do not read, silence is our own doing.
            if !peer.isThrottled, now - peer.lastReceived >= Self.silenceLimit {
                disconnect(peer, .failed)
                continue
            }
            if now - peer.lastSent >= Self.keepAliveInterval { send(.keepAlive, to: peer) }
            if !peer.isThrottled, let oldest = peer.requests.values.min(), now - max(oldest, peer.lastBlock) >= Self.blockTimeout {
                peer.isSnubbed = true
                peer.pipeline = 1
                releaseRequests(of: peer)
            }
        }
    }

    /// Everything asked of this peer goes to others.
    private func releaseRequests(of peer: Peer) {
        for block in Array(peer.requests.keys) { peer.drop(block) }
        content?.picker.releaseAll(of: peer.id)
    }

    // MARK: Reading

    private func read(_ peer: Peer) {
        peer.stream.read(minimum: 1, maximum: Self.readSize) { [weak self, id = peer.id] data, isAtEnd in
            self?.post { $0.received(id, data, isAtEnd) }
        }
    }

    private func received(_ id: SourceID, _ data: Data, _ isAtEnd: Bool) {
        guard let peer = peers[id] else { return }
        // While draining, only the end of the stream is of interest.
        if phase == .draining || phase == .stopping {
            if isAtEnd { disconnect(peer, .useless) } else { read(peer) }
            return
        }
        var payload = 0
        if !data.isEmpty {
            peer.lastReceived = now
            peer.parser.append(data)
            do {
                for message in try peer.parser.messages() {
                    if case .piece(_, _, let block) = message { payload += block.count }
                    guard handle(message, from: peer) else { return disconnect(peer, .violation) }
                    // The message may have ended the connection, or the session.
                    guard peers[id] != nil else { return }
                }
            } catch {
                return disconnect(peer, .violation)
            }
        }
        guard !isAtEnd else { return disconnect(peer, .failed) }
        requestMore(peer)
        if hasReleasedBlocks {
            hasReleasedBlocks = false
            for other in peers.values where other.id != id { requestMore(other) }
        }

        let start = now
        let delay = payload > 0 ? SessionLimits.delay(limits.download, payload) : .zero
        guard delay > .zero else { return read(peer) }
        // Not reading fills the peer's window: that is what slows it down.
        peer.isThrottled = true
        after(delay, since: start) { session in
            guard let peer = session.peers[id] else { return }
            peer.isThrottled = false
            peer.lastBlock = session.now
            peer.lastReceived = session.now
            session.read(peer)
        }
    }

    /// False: the message is not allowed.
    private func handle(_ message: PeerMessage, from peer: Peer) -> Bool {
        switch message {
        case .keepAlive, .unknown: return true
        case .choke:
            peer.isChoking = true
            // With the fast extension it answers each request, also those it will not serve.
            if peer.fast == nil { releaseRequests(of: peer) }
        case .unchoke:
            peer.isChoking = false
            peer.fast?.refused = [:]
        case .interested:
            guard !peer.isInterested else { break }
            peer.isInterested = true
            // Who is unchoked already, or has everything, changes nothing.
            if peer.amChoking, !peer.isSeed, peers.values.count(where: { !$0.amChoking }) < limits.uploadSlots { rechoke(now, isScheduled: false) }
        case .notInterested:
            peer.isInterested = false
        case .have(let piece): return receivedHave(piece, from: peer)
        case .bitfield(let bits): return receivedBitfield(bits, from: peer)
        case .request(let block): return receivedRequest(block, from: peer)
        case .cancel(let block):
            guard peer.uploads.contains(block) else { break }
            peer.uploads.removeAll { $0 == block }
            reject(block, of: peer)
        case .suggest(let piece): return receivedSuggestion(piece, from: peer)
        case .haveAll: return receivedHaveAll(true, from: peer)
        case .haveNone: return receivedHaveAll(false, from: peer)
        case .reject(let block): return receivedReject(block, from: peer)
        case .allowedFast(let piece): return receivedAllowedFast(piece, from: peer)
        case .piece(let index, let offset, let data):
            return receivedBlock(BlockRequest(piece: index, offset: offset, length: data.count), data, from: peer)
        case .port(let port):
            if port != 0, !isPrivate, let node = PeerAddress(ip: peer.stream.remote.ip, port: port) {
                for source in services.peerSources { source.nodeOffered(node) }
            }
        case .extended(let id, let payload): return receivedExtended(id, payload, from: peer)
        case .hashRequest(let request): return receivedHashRequest(request, from: peer)
        case .hashes(let request, let hashes): return receivedHashes(request, hashes, from: peer)
        case .hashReject(let request): return receivedHashReject(request, from: peer)
        }
        return true
    }

    private func receivedHave(_ piece: Int, from peer: Peer) -> Bool {
        guard let content else {
            // Without metadata the number of pieces is unknown, so only the amount can be limited.
            guard peer.earlyHaves.count < 100_000 else { return false }
            peer.earlyHaves.insert(piece)
            return true
        }
        guard content.geometry.isValid(piece) else { return false }
        guard peer.have?[piece] == false else { return true }
        peer.have?[piece] = true
        if let have = peer.have { self.content?.picker.sourceGained(piece, have) }
        peerGained(piece, peer)
        haveChanged(peer)
        if !peer.amInterested, !content.isFinished, content.picker.isNeeded(piece) { setInterested(true, peer) }
        return true
    }

    private func receivedBitfield(_ bits: Data, from peer: Peer) -> Bool {
        guard peer.mayStillSendBitfield else { return false }
        peer.mayStillSendBitfield = false
        guard let content else {
            peer.earlyBitfield = bits
            return true
        }
        guard peer.have?.setCount == 0, let have = Bitfield(count: content.geometry.pieceCount, wire: bits) else { return false }
        peer.have = have
        gainedPieces(peer)
        return true
    }

    /// The peer has said what it has.
    func gainedPieces(_ peer: Peer) {
        guard let have = peer.have else { return }
        content?.picker.addSource(have)
        grantFastPieces(to: peer)
        peerBegan(peer)
        haveChanged(peer)
        updateInterest(peer)
    }

    private func haveChanged(_ peer: Peer) {
        guard peer.wantsNothing else { return }
        if let address = peer.listenAddress { known[address]?.isSeed = true }
        if phase == .seeding {
            if peer.isSeed { seedAppeared(peer) }
            disconnect(peer, .useless)
        }
    }

    func updateInterest(_ peer: Peer) {
        guard let content, let have = peer.have else { return }
        setInterested(!content.isFinished && content.picker.needsAny(of: have), peer)
    }

    private func setInterested(_ value: Bool, _ peer: Peer) {
        guard peer.amInterested != value else { return }
        peer.amInterested = value
        send(value ? .interested : .notInterested, to: peer)
    }

    // MARK: Downloading

    /// Lets the picker start pieces as far as all torrents together have room for them.
    func withinWriteCache(_ pick: (inout PiecePicker) -> [BlockRequest]?) -> [BlockRequest]? {
        guard content != nil else { return nil }
        return services.writeCache.take(job.id) { limit in
            content?.picker.cacheLimit = limit
            return (content?.picker.run(pick) ?? nil, content?.picker.bufferedBytes ?? 0)
        }
    }

    func requestMore(_ peer: Peer) {
        guard phase == .downloading, peer.isReady, peer.amInterested, let have = requestable(of: peer) else { return }
        // About one second of data on its way.
        let target = peer.isSnubbed ? 1 : max(Peer.initialPipeline, Int(min(peer.download.bytesPerSecond, 1e9)) / PieceGeometry.blockSize + Peer.initialPipeline)
        peer.pipeline = min(target, Peer.maximumPipeline, peer.handshake?.requestQueue ?? Peer.maximumPipeline)
        let count = peer.pipeline - peer.requests.count
        guard count > 0 else { return }
        let blocks = withinWriteCache { $0.pick(for: peer.id, have: have, count: count, preferring: peer.fast?.suggested ?? []) } ?? []
        for block in blocks {
            peer.requests[block] = now
            peer.dropped.remove(block)
            send(.request(block), to: peer)
        }
    }

    private func receivedBlock(_ block: BlockRequest, _ data: Data, from peer: Peer) -> Bool {
        guard let content, content.geometry.contains(block) else { return false }
        if peer.requests.removeValue(forKey: block) == nil, peer.dropped.remove(block) == nil {
            peer.unsolicited += 1
            return peer.unsolicited <= Self.maximumUnsolicited
        }
        peer.lastBlock = now
        peer.isSnubbed = false
        peer.download.add(data.count)
        peer.downloaded += Int64(data.count)
        downloadMeter.add(data.count)
        services.statistics.downloaded(data.count)
        sessionDownloaded += Int64(data.count)
        accept(block, data, from: peer.id)
        return true
    }

    /// Takes a block that a peer or a web seed was asked for.
    func accept(_ block: BlockRequest, _ data: Data, from source: SourceID) {
        guard phase == .downloading, case .accepted(let others, let completed)? = content?.picker.receive(block, data, from: source)
        else { return }
        for id in others {
            guard let other = peers[id], other.requests[block] != nil else { continue }
            other.drop(block)
            send(.cancel(block), to: other)
            requestMore(other)
        }
        if let completed { verify(completed) }
    }

    /// Hashes a complete piece, writes it if it is right, and comes back with the result.
    private func verify(_ completed: PiecePicker.CompletedPiece) {
        guard let content else { return }
        let (verifier, storage, geometry, epoch) = (content.verifier, content.storage, content.geometry, epoch)
        let needsDigests = suspects[completed.piece] != nil
        HashQueue.shared.async { [weak self] in
            func digests() -> [Data] { completed.parts.map { Data(Insecure.SHA1.hash(data: $0)) } }
            let node: Hash32?
            switch verifier.check(piece: completed.piece, completed.parts) {
            case .valid(let found): node = found
            case .disagreement:
                self?.post { $0.hashSetsDisagree(epoch) }
                return
            case .unmatched(let node):
                let wrong = digests()
                self?.post {
                    $0.remember(unmatched: node, piece: completed.piece, epoch)
                    $0.pieceFailed(completed, wrong, epoch)
                }
                return
            case .wrong(let leaves):
                let wrong = digests()
                self?.post { if let leaves { $0.pieceDoubted(completed, leaves, wrong, epoch) } else { $0.pieceFailed(completed, wrong, epoch) } }
                return
            }
            let right = needsDigests ? digests() : []
            var data = Data(capacity: completed.parts.reduce(0) { $0 + $1.count })
            for part in completed.parts { data.append(part) }
            // Padding is not stored and is read as zeros (BEP 47): no check and nobody who gets the piece
            // from here would find it right.
            if geometry.hasFilledPadding(data, piece: completed.piece) {
                self?.post { if $0.epoch == epoch { $0.refusePadding() } }
                return
            }
            storage.post { [weak self, data] storage in
                do throws(StorageError) {
                    try storage.write(data, piece: completed.piece)
                    self?.post { $0.pieceStored(completed.piece, right, node, epoch) }
                } catch {
                    self?.post { if $0.epoch == epoch { $0.diskFailed(error) } }
                }
            }
        }
    }

    private func refusePadding() { Task { await end(.fail(.invalidTorrent("padding files that are not empty"))) } }

    private func pieceStored(_ piece: Int, _ digests: [Data], _ node: Hash32?, _ epoch: Int) {
        guard epoch == self.epoch, phase == .downloading || phase == .stopping, let content else { return }
        self.content?.pieceVerified(piece)
        downloaded += Int64(content.geometry.size(of: piece))
        guard phase == .downloading else { return }
        forgetProof(of: piece)
        if let node {
            confirmLater(piece, node)
            compareHashSets()
        }
        if let accused = suspects.removeValue(forKey: piece), !digests.isEmpty {
            // Now it is known which blocks were wrong. One strike for each failed piece and sender.
            let guilty = Set(accused.filter { $0.block < digests.count && $0.digest != digests[$0.block] }.map(\.source))
            for source in guilty { strike(source) }
        }
        nameCompletedFiles(piece)
        for peer in peers.values where peer.isReady {
            send(.have(piece), to: peer)
            grantFastPieces(to: peer, new: piece)
        }
        if self.content?.picker.isComplete == true {
            for peer in peers.values where peer.isReady { updateInterest(peer) }
            finishDownload()
        }
    }

    func pieceFailed(_ completed: PiecePicker.CompletedPiece, _ digests: [Data], _ epoch: Int) {
        guard epoch == self.epoch, phase == .downloading else { return }
        let senders = Set(completed.suppliers)
        if senders.count == 1, let sender = senders.first {
            content?.picker.pieceFailed(completed.piece, excluding: sender)
            strike(sender)
        } else {
            // Any of them may have lied. The piece now comes from one source, which settles it.
            content?.picker.pieceFailed(completed.piece, excluding: nil)
            suspects[completed.piece] = zip(completed.suppliers, digests).enumerated().compactMap { block, entry in
                blockSource(entry.0).map { Suspect(source: $0, block: block, digest: entry.1) }
            }
        }
    }

    // MARK: Uploading

    func rechoke(_ now: Duration, isScheduled: Bool = true) {
        if isScheduled { nextChoke = now + Choker.interval }
        let interested = peers.values.filter { $0.isReady && $0.isInterested && !($0.isSeed) }.map {
            Choker.Candidate(id: $0.id, rate: isComplete ? $0.upload.bytesPerSecond : $0.download.bytesPerSecond,
                             // Of no meaning once nothing is expected from anybody.
                             isSnubbed: !isComplete && $0.isSnubbed)
        }
        let chosen = choker.choose(interested, slots: limits.uploadSlots, now: now)
        for peer in peers.values where peer.isReady {
            let choke = !chosen.contains(peer.id)
            guard peer.amChoking != choke else { continue }
            peer.amChoking = choke
            send(choke ? .choke : .unchoke, to: peer)
            if choke { rejectQueued(of: peer) } else { peer.ignoredRequests = 0 }
        }
    }

    private func receivedRequest(_ block: BlockRequest, from peer: Peer) -> Bool {
        guard let content, content.geometry.containsServable(block), block.length <= Self.largestServedBlock else { return false }
        // Pieces it was not told of while we are super-seeding: there is no harm in asking.
        let isShown = superSeeder?.mayRequest(block.piece, peer.id) != false
        // Once complete, pieces shared with files that were left out are gone, but it may have been told of them.
        let isGone = content.isFinished && !content.picker.verified[block.piece]
        let isServable = isShown && content.picker.verified[block.piece] && peer.uploads.count < Self.maximumUploadQueue
        // Choking, or something only a peer with the fast extension may ask for.
        guard isServable || peer.amChoking || peer.fast != nil || !isShown || isGone else { return false }
        guard !peer.uploads.contains(block) else { return true }
        guard isServable, !peer.amChoking || spendGrant(block, of: peer) else {
            // Normal for a moment after a choke; a flood is not.
            reject(block, of: peer)
            peer.ignoredRequests += 1
            return peer.ignoredRequests <= Self.maximumUploadQueue
        }
        peer.uploads.append(block)
        upload(to: peer)
        return true
    }

    /// What a block takes of the window: a read and a write cost memory however short they are.
    private static func uploadCost(of block: BlockRequest) -> Int { max(block.length, PieceGeometry.blockSize) }

    private func upload(to peer: Peer) {
        guard let storage = content?.storage else { return }
        while !peer.isUploadDelayed, peer.uploading < Self.uploadWindow, !peer.uploads.isEmpty {
            let block = peer.uploads.removeFirst()
            peer.uploading += Self.uploadCost(of: block)
            storage.post { [weak self, id = peer.id] storage in
                let result: Result<Data, StorageError>
                do throws(StorageError) { result = .success(try storage.readForUpload(block)) } catch { result = .failure(error) }
                self?.post { $0.uploadRead(id, block, result) }
            }
            let start = now
            let delay = SessionLimits.delay(limits.upload, block.length)
            if delay > .zero {
                peer.isUploadDelayed = true
                after(delay, since: start) { [id = peer.id] session in
                    guard let peer = session.peers[id] else { return }
                    peer.isUploadDelayed = false
                    session.upload(to: peer)
                }
            }
        }
    }

    private func uploadRead(_ id: SourceID, _ block: BlockRequest, _ result: Result<Data, StorageError>) {
        guard let peer = peers[id] else { return }
        guard case .success(let data) = result else {
            peer.uploading -= Self.uploadCost(of: block)
            reject(block, of: peer)
            if case .failure(let error) = result { uploadFailed(error) }
            return
        }
        guard isNetworking else { return }
        flush(peer)
        let frame = PeerMessage.piece(index: block.piece, offset: block.offset, data: data).encoded
        peer.lastSent = now
        // Counted when handed over, so that a seeding goal is not overshot by what is on its way.
        peer.upload.add(data.count)
        peer.uploaded += Int64(data.count)
        uploadMeter.add(data.count)
        services.statistics.uploaded(data.count)
        uploaded += Int64(data.count)
        sessionUploaded += Int64(data.count)
        peer.stream.write(frame) { [weak self] isOpen in
            self?.post { session in
                guard let peer = session.peers[id] else { return }
                guard isOpen else { return session.disconnect(peer, .failed) }
                peer.uploading -= Self.uploadCost(of: block)
                session.upload(to: peer)
            }
        }
    }

    // MARK: Extensions

    func sendExtensionHandshake(_ peer: Peer) {
        guard let host else { return }
        var messages: [String: UInt8] = [:]
        var fields: [String: Bencode] = [:]
        for (index, handler) in handlers.enumerated() {
            guard handler.isOffered(host) else { continue }
            messages[handler.name] = UInt8(index + 1)
            fields.merge(handler.handshakeFields(host)) { first, _ in first }
        }
        if isComplete { fields["upload_only"] = .integer(1) }
        send(.extended(id: 0, payload: ExtensionHandshake.encode(messages: messages, port: services.port().listening.map { _ in services.port().announced },
                                                                 extra: fields)), to: peer)
    }

    private func receivedExtended(_ id: UInt8, _ payload: Data, from peer: Peer) -> Bool {
        guard peer.capabilities.contains(.extensionProtocol), let host else { return false }
        guard id == 0 else {
            // An id we never gave out may belong to an extension dropped for a private torrent.
            guard Int(id) <= handlers.count else { return true }
            return handlers[Int(id) - 1].receive(payload, from: peer.id, host)
        }
        guard let handshake = ExtensionHandshake(payload) else { return false }
        peer.handshake = handshake
        if let value = handshake.fields["upload_only"]?.integerValue { peer.isUploadOnly = value != 0 }
        if peer.isIncoming, peer.listenAddress == nil, let port = handshake.port, let address = PeerAddress(ip: peer.stream.remote.ip, port: port) {
            peer.listenAddress = address
            identities[peer.id] = peer.identity
            if services.bans.contains(address.banKey) {
                disconnect(peer, .banned)
                return true
            }
            addPeers([address], .incoming, swarm: peer.swarm)
            if known[address]?.connection == nil { known[address]?.connection = peer.id }
            known[address]?.hasConnected = true
        }
        haveChanged(peer)
        guard peers[peer.id] != nil else { return true }
        for handler in handlers where handshake.messages[handler.name] != nil { handler.peerReady(peer.id, handshake, host) }
        return true
    }

    /// Called through `ExtensionHost`.
    func sendExtended(_ payload: Data, _ name: String, to id: SourceID) -> Bool {
        guard let peer = peers[id], peer.isReady, let message = peer.handshake?.messages[name] else { return false }
        send(.extended(id: message, payload: payload), to: peer)
        return true
    }

    // MARK: Writing

    /// Messages of one turn go out together.
    func send(_ message: PeerMessage, to peer: Peer) {
        guard peer.isReady else { return }
        peer.outbox.append(message.encoded)
        guard !peer.isFlushing else { return }
        peer.isFlushing = true
        post { [id = peer.id] session in
            guard let peer = session.peers[id] else { return }
            session.flush(peer)
        }
    }

    func flush(_ peer: Peer) {
        peer.isFlushing = false
        guard !peer.outbox.isEmpty else { return }
        let data = peer.outbox
        peer.outbox = Data()
        write(data, to: peer)
    }

    private func write(_ data: Data, to peer: Peer) {
        peer.lastSent = now
        peer.unsent += data.count
        // A peer that keeps talking but never reads must not fill our memory.
        guard peer.unsent <= Self.maximumUnsent else { return disconnect(peer, .violation) }
        peer.stream.write(data) { [weak self, id = peer.id, count = data.count] isOpen in
            self?.post { session in
                guard let peer = session.peers[id] else { return }
                peer.unsent -= count
                if !isOpen { session.disconnect(peer, .failed) }
            }
        }
    }
}
