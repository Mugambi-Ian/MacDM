import Foundation

/// `ut_metadata` (BEP 9): fetches the `info` dictionary of a magnet link from peers, and serves ours.
///
/// Nothing a peer sends is used before the whole matches the info-hash, which the session checks;
/// this class does not know what kind of hash that is. The first attempt collects pieces from up to
/// four peers. If the result is wrong there is no telling who lied, so from then on each attempt
/// comes from a single peer, up to four of them side by side.
final class MetadataExchange: MetadataFetching {
    static let maximumSize: Int64 = 10 * 1024 * 1024
    static let pieceSize = 16 * 1024
    static let maximumSources = 4
    /// Questions on their way to one peer.
    static let pipeline = 4
    /// Without an answer for this long, a peer's pieces go to others and it is left alone for a while.
    static let answerTimeout = Duration.seconds(10)
    static let pauseAfterFailure = Duration.seconds(60)
    /// When nothing else is left to ask for, a piece that is this late is asked of a second peer.
    static let duplicateAfter = Duration.seconds(2)
    private static let maximumUnsolicited = 100

    // Serving.
    private static let maximumQueue = 640
    /// Requests that we refuse before we end the connection.
    private static let maximumRefused = 1_000
    private static let maximumPiecesPerTick = 16

    private enum Kind: Int64 { case request = 0, data = 1, reject = 2 }

    private struct Assembly {
        let size: Int
        let started: Duration
        var pieces: [Data?]
        var suppliers: Set<SourceID> = []
        var missing: Int

        init(size: Int, started: Duration) {
            self.size = size
            self.started = started
            missing = MetadataExchange.pieceCount(size)
            pieces = Array(repeating: nil, count: missing)
        }

        /// A peer that answers just often enough must not keep better ones waiting for ever.
        func isSlow(_ now: Duration) -> Bool { now - started >= .seconds(30) + .milliseconds(500) * pieces.count }
    }

    private struct Source {
        /// What the peer says it has. nil: nothing, or nonsense.
        var size: Int?
        var asked: [Int: Duration] = [:]
        /// Asked at any time: an answer is welcome even when late.
        var everAsked: Set<Int> = []
        var lastAnswer = Duration.zero
        var pausedUntil = Duration.zero
        /// Caught lying: never asked again.
        var isLiar = false
        var unsolicited = 0

        // Serving.
        var queue: [Int] = []
        var served = 0
        var refused = 0
        var nextServing = Duration.zero
    }

    let name = "ut_metadata"

    private var isFetching = false
    private var sources: [SourceID: Source] = [:]
    /// Filled by several peers. nil once that has failed.
    private var shared: Assembly?
    private var mayShare = true
    /// After a failure: one for each peer.
    private var single: [SourceID: Assembly] = [:]
    /// Took part in the failure.
    private var suspects: Set<SourceID> = []
    /// Caught lying, under what a ban would apply to: a new connection does not clear it.
    private var liars: Set<PeerAddress> = []
    private static let maximumLiars = 2_000
    private var now = Duration.zero

    static func pieceCount(_ size: Int) -> Int { (size + pieceSize - 1) / pieceSize }
    static func length(of piece: Int, size: Int) -> Int { min(pieceSize, size - piece * pieceSize) }

    func isOffered(_ host: ExtensionHost) -> Bool { !host.isPrivate }

    /// Peers of a private torrent got the metadata where they got the torrent.
    private func servable(_ host: ExtensionHost) -> Data? { host.isPrivate ? nil : host.rawInfo }

    func handshakeFields(_ host: ExtensionHost) -> [String: Bencode] {
        servable(host).map { ["metadata_size": .integer(Int64($0.count))] } ?? [:]
    }

    // MARK: Session events

    func begin(_ infoHash: InfoHash, _ host: ExtensionHost) { isFetching = true }

    func peerReady(_ peer: SourceID, _ handshake: ExtensionHandshake, _ host: ExtensionHost) {
        now = host.now
        let size = handshake.fields["metadata_size"]?.integerValue.flatMap { (1...Self.maximumSize).contains($0) ? Int($0) : nil }
        if let old = sources[peer]?.size, old != size { leave(peer) }
        sources[peer, default: Source()].size = size
        if let key = host.banKey(of: peer), liars.contains(key) { sources[peer]?.isLiar = true }
        fetch(host)
    }

    func peerGone(_ peer: SourceID, _ host: ExtensionHost) {
        leave(peer)
        sources[peer] = nil
        fetch(host)
    }

    func tick(_ now: Duration, _ host: ExtensionHost) {
        self.now = now
        for (id, source) in sources where !source.queue.isEmpty { serve(id, host) }
        guard isFetching else { return }
        for (id, source) in sources where !source.asked.isEmpty && now - source.lastAnswer >= Self.answerTimeout { pause(id) }
        makeRoom()
        fetch(host)
    }

    func receive(_ payload: Data, from peer: SourceID, _ host: ExtensionHost) -> Bool {
        now = host.now
        guard let (header, length) = try? BencodeDecoder.decodePrefix(payload), let type = header["msg_type"]?.integerValue,
              let piece = header["piece"]?.integerValue.flatMap({ Int(exactly: $0) }), piece >= 0
        else { return false }
        if sources[peer] == nil { sources[peer] = Source() }
        // Other kinds may come in later versions and are to be ignored.
        switch Kind(rawValue: type) {
        case .request: return requested(piece, by: peer, host)
        case .data: return received(piece, Data(payload.dropFirst(length)), total: header["total_size"]?.integerValue, from: peer, host)
        case .reject:
            // It may not have the metadata yet.
            if sources[peer]?.asked[piece] != nil {
                pause(peer)
                fetch(host)
            }
            return true
        case nil: return true
        }
    }

    // MARK: Fetching

    /// Forgets what the peer was asked for, and what came from it alone.
    private func leave(_ peer: SourceID) {
        sources[peer]?.asked = [:]
        single[peer] = nil
    }

    private func pause(_ peer: SourceID) {
        leave(peer)
        sources[peer]?.pausedUntil = now + Self.pauseAfterFailure
    }

    /// Gives up on what is slow, if there is somebody else to try.
    private func makeRoom() {
        if let shared, shared.isSlow(now), sources.values.contains(where: { isUsable($0) && $0.size != shared.size }) {
            // Peers disagree about the size, and those with this one are getting nowhere.
            startSingly()
        }
        if sources.contains(where: { isUsable($0.value) && single[$0.key] == nil }) {
            for (id, assembly) in single where assembly.isSlow(now) { pause(id) }
        }
    }

    private func startSingly() {
        shared = nil
        mayShare = false
        for id in sources.keys { leave(id) }
    }

    private func isUsable(_ source: Source) -> Bool { source.size != nil && !source.isLiar && source.pausedUntil <= now }

    private func fetch(_ host: ExtensionHost) {
        guard isFetching else { return }
        if mayShare { fetchShared(host) } else { fetchSingly(host) }
    }

    private func fetchShared(_ host: ExtensionHost) {
        // The size most peers agree on. An assembly nobody can add to any more is given up.
        let sizes = Dictionary(grouping: sources.values.filter(isUsable).compactMap(\.size)) { $0 }.mapValues(\.count)
        if let size = shared?.size, sizes[size] == nil { shared = nil }
        if shared == nil, let best = sizes.max(by: { ($0.value, $1.key) < ($1.value, $0.key) })?.key { shared = Assembly(size: best, started: now) }
        guard let assembly = shared else { return }

        var active = sources.count { !$0.value.asked.isEmpty }
        for id in sources.keys.sorted() {
            guard let source = sources[id], isUsable(source), source.size == assembly.size else { continue }
            guard !source.asked.isEmpty || active < Self.maximumSources else { continue }
            let wasIdle = source.asked.isEmpty
            while sources[id].map({ $0.asked.count < Self.pipeline }) ?? false, let piece = nextSharedPiece(assembly, for: id) {
                guard ask(piece, id, host) else { break }
            }
            if wasIdle, sources[id]?.asked.isEmpty == false { active += 1 }
        }
    }

    private func nextSharedPiece(_ assembly: Assembly, for id: SourceID) -> Int? {
        var askedAt: [Int: (last: Duration, count: Int)] = [:]
        for source in sources.values {
            for (piece, time) in source.asked { askedAt[piece] = (max(time, askedAt[piece]?.last ?? time), (askedAt[piece]?.count ?? 0) + 1) }
        }
        let missing = assembly.pieces.indices.filter { assembly.pieces[$0] == nil }
        return missing.first { askedAt[$0] == nil } ?? missing.first { piece in
            guard sources[id]?.asked[piece] == nil, let asked = askedAt[piece] else { return false }
            return asked.count < 2 && now - asked.last >= Self.duplicateAfter
        }
    }

    private func fetchSingly(_ host: ExtensionHost) {
        // Peers that may have taken part in the failure come after those that did not.
        for id in sources.keys.sorted(by: { (suspects.contains($0) ? 1 : 0, $0) < (suspects.contains($1) ? 1 : 0, $1) }) {
            guard let source = sources[id], isUsable(source), let size = source.size else { continue }
            if single[id] == nil {
                guard single.count < Self.maximumSources else { continue }
                single[id] = Assembly(size: size, started: now)
            }
            guard let assembly = single[id] else { continue }
            for piece in assembly.pieces.indices where assembly.pieces[piece] == nil && sources[id]?.asked[piece] == nil {
                guard sources[id].map({ $0.asked.count < Self.pipeline }) ?? false, ask(piece, id, host) else { break }
            }
        }
    }

    private func ask(_ piece: Int, _ peer: SourceID, _ host: ExtensionHost) -> Bool {
        guard host.send(Self.message(.request, piece), extension: name, to: peer) else {
            pause(peer)
            return false
        }
        if sources[peer]?.asked.isEmpty == true { sources[peer]?.lastAnswer = now }
        sources[peer]?.asked[piece] = now
        sources[peer]?.everAsked.insert(piece)
        return true
    }

    private func received(_ piece: Int, _ data: Data, total: Int64?, from peer: SourceID, _ host: ExtensionHost) -> Bool {
        guard let source = sources[peer] else { return true }
        guard source.everAsked.contains(piece) else {
            sources[peer]?.unsolicited += 1
            return source.unsolicited < Self.maximumUnsolicited
        }
        guard isFetching, !source.isLiar, let size = source.size else { return true }
        // It answers what we asked, but not with what it promised.
        guard piece < Self.pieceCount(size), data.count == Self.length(of: piece, size: size), total.map({ $0 == Int64(size) }) ?? true else {
            host.strike(peer)
            return false
        }
        sources[peer]?.asked[piece] = nil
        sources[peer]?.lastAnswer = now

        if mayShare {
            guard shared?.size == size, shared?.pieces[piece] == nil else { return true }
            shared?.pieces[piece] = data
            shared?.missing -= 1
            shared?.suppliers.insert(peer)
        } else {
            guard single[peer]?.pieces[piece] == nil, single[peer] != nil else { return true }
            single[peer]?.pieces[piece] = data
            single[peer]?.missing -= 1
            single[peer]?.suppliers.insert(peer)
        }
        host.metadataProgressed()
        guard let assembly = mayShare ? shared : single[peer], assembly.missing == 0 else {
            fetch(host)
            return true
        }
        return completed(assembly, host)
    }

    private func completed(_ assembly: Assembly, _ host: ExtensionHost) -> Bool {
        let rawInfo = assembly.pieces.reduce(into: Data(capacity: assembly.size)) { $0.append($1 ?? Data()) }
        if host.metadataArrived(rawInfo) {
            isFetching = false
            shared = nil
            single = [:]
            for id in sources.keys { sources[id]?.asked = [:] }
            return true
        }
        startSingly()
        if assembly.suppliers.count == 1, let liar = assembly.suppliers.first {
            sources[liar]?.isLiar = true
            if liars.count < Self.maximumLiars, let key = host.banKey(of: liar) { liars.insert(key) }
        } else {
            suspects = assembly.suppliers
        }
        // May disconnect some, which comes back here through `peerGone`.
        for id in assembly.suppliers { host.strike(id) }
        fetch(host)
        return true
    }

    // MARK: Serving

    private func requested(_ piece: Int, by peer: SourceID, _ host: ExtensionHost) -> Bool {
        guard let source = sources[peer] else { return true }
        guard let info = servable(host), piece < Self.pieceCount(info.count), source.queue.count < Self.maximumQueue,
              // Everything twice is enough for anyone.
              source.served + source.queue.count < Self.pieceCount(info.count) * 2 + 8
        else {
            sources[peer]?.refused += 1
            guard source.refused < Self.maximumRefused else { return false }
            host.send(Self.message(.reject, piece), extension: name, to: peer)
            return true
        }
        sources[peer]?.queue.append(piece)
        serve(peer, host)
        return true
    }

    /// Counts against the upload limit like any other data.
    private func serve(_ peer: SourceID, _ host: ExtensionHost) {
        guard let info = servable(host) else {
            sources[peer]?.queue = []
            return
        }
        for _ in 0..<Self.maximumPiecesPerTick {
            guard let source = sources[peer], source.nextServing <= now, let piece = source.queue.first else { return }
            let start = info.startIndex + piece * Self.pieceSize
            let length = Self.length(of: piece, size: info.count)
            let sent = host.send(Self.message(.data, piece, total: info.count) + info[start..<(start + length)], extension: name, to: peer)
            sources[peer]?.queue.removeFirst()
            sources[peer]?.served += 1
            guard sent else { continue }
            sources[peer]?.nextServing = now + host.chargeUpload(length)
        }
    }

    private static func message(_ kind: Kind, _ piece: Int, total: Int? = nil) -> Data {
        var fields: [String: Bencode] = ["msg_type": .integer(kind.rawValue), "piece": .integer(Int64(piece))]
        if let total { fields["total_size"] = .integer(Int64(total)) }
        return Bencode.object(fields).encoded()
    }
}
