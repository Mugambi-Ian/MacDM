import Foundation
import MacDMModels

/// Whoever supplies blocks: a connected peer, or a web seed, which has every piece and is never choked. The picker knows sources only by this number.
typealias SourceID = Int

/// What a selection strategy may know about a piece.
struct PieceCandidate: Sendable {
    var piece: Int
    /// -1, 0, 1: the highest of the wanted files it touches.
    var priority: Int
    /// Connected sources that have it.
    var availability: Int
}

/// Decides which new piece to start. Rarest first now; sequential and first/last-piece-first later.
protocol PieceSelecting: Sendable {
    /// `candidates` is not empty; none is started yet and the source has all of them.
    /// Returns one of their piece numbers.
    func select(from candidates: [PieceCandidate], verifiedCount: Int) -> Int
}

/// Highest priority first; the first 4 pieces at random, then the rarest, ties at random.
struct RarestFirst: PieceSelecting {
    static let randomPieces = 4

    func select(from candidates: [PieceCandidate], verifiedCount: Int) -> Int {
        let isRandom = verifiedCount < Self.randomPieces
        func rank(_ candidate: PieceCandidate) -> (Int, Int) { (-candidate.priority, isRandom ? 0 : candidate.availability) }
        var best = rank(candidates[0])
        var ties = 0
        for candidate in candidates {
            let rank = rank(candidate)
            if rank < best { (best, ties) = (rank, 1) } else if rank == best { ties += 1 }
        }
        // One random number, not one for each tie: there can be 50,000.
        var left = Int.random(in: 0..<ties)
        for candidate in candidates where rank(candidate) == best {
            if left == 0 { return candidate.piece }
            left -= 1
        }
        return candidates[0].piece
    }
}

/// Tracks every piece and block that is still missing and hands out requests (spec/13 section 6.6).
/// Buffers received blocks until their piece is complete, within a limit.
struct PiecePicker {
    private struct Block {
        var data: Data?
        /// From whom `data` came.
        var supplier: SourceID?
        var requested: [SourceID] = []
    }

    private struct Partial {
        var blocks: [Block]
        var missing: Int
        /// Blocks neither received nor requested.
        var open: Int
        let order: Int
        let size: Int
        /// After a failed check the piece comes from a single source, so that its result says who lied.
        var isExclusive: Bool
        var owner: SourceID?
    }

    struct CompletedPiece: Sendable {
        var piece: Int
        var parts: [Data]
        var suppliers: [SourceID]
    }

    enum Received {
        /// Not asked for, or already there.
        case unwanted
        /// Sources that were asked for the same block and should be told not to send it.
        case accepted(cancel: [SourceID], completed: CompletedPiece?)
    }

    private let geometry: PieceGeometry
    var strategy: any PieceSelecting
    /// Bytes of started pieces that may be in memory, including those being checked and written.
    var cacheLimit: Int

    /// On disk and right.
    private(set) var verified: Bitfield
    /// nil: not wanted.
    private var priorities: [Int?]
    private var availability: [Int]
    /// Sources that have everything are counted once instead of in every piece.
    private var completeSources = 0
    /// They have everything too, but are no copies among peers.
    var webSeeds = 0
    private var partials: [Int: Partial] = [:]
    /// Complete and being checked or written.
    private var settling: Set<Int> = []
    /// Wanted, not verified, not started.
    private var waiting: Bitfield
    private var exclusive: Set<Int> = []
    /// These sources sent the piece wrong; others come first.
    private var excluded: [Int: Set<SourceID>] = [:]
    private var cachedBytes = 0
    private var counter = 0
    /// Sum of `open` over `partials`.
    private var openBlocks = 0

    init(geometry: PieceGeometry, verified: Bitfield, priorities: [Int?], strategy: any PieceSelecting = RarestFirst(),
         cacheLimit: Int = WriteCache.limit) {
        self.geometry = geometry
        self.verified = verified
        self.priorities = priorities
        self.strategy = strategy
        self.cacheLimit = cacheLimit
        availability = [Int](repeating: 0, count: geometry.pieceCount)
        waiting = Bitfield(count: geometry.pieceCount)
        for piece in 0..<geometry.pieceCount where priorities[piece] != nil && !verified[piece] { waiting[piece] = true }
    }

    // MARK: State

    var isComplete: Bool { waiting.isEmpty && partials.isEmpty && settling.isEmpty }
    func isNeeded(_ piece: Int) -> Bool { geometry.isValid(piece) && priorities[piece] != nil && !verified[piece] }
    var startedPieces: [Int] { Array(partials.keys) }
    /// Bytes received for pieces that are not complete.
    var bufferedBytes: Int { cachedBytes }
    /// Pieces are being checked or written.
    var isSettling: Bool { !settling.isEmpty }

    /// Whether a source with these pieces has something this torrent still needs.
    func needsAny(of have: Bitfield) -> Bool {
        guard have.hasAny(notIn: verified) else { return false }
        if have.isComplete { return !isComplete }
        return waiting.hasAny(in: have) || partials.keys.contains { have[$0] } || settling.contains { have[$0] }
    }

    /// Copies among the sources: whole ones, plus the share of pieces that have one more.
    func distributedCopies() -> Double {
        guard let least = availability.min() else { return 0 }
        let more = availability.count { $0 > least }
        return Double(completeSources + least) + Double(more) / Double(availability.count)
    }

    /// Received blocks of a started piece, for the progress map.
    func receivedBytes(of piece: Int) -> Int {
        partials[piece]?.blocks.reduce(0) { $0 + ($1.data?.count ?? 0) } ?? 0
    }

    /// Started pieces, oldest first, and what has arrived of each. The number counts all of them.
    func startedPieces(limit: Int) -> [TorrentProgress.PieceMap.Started] {
        partials.sorted { $0.value.order < $1.value.order }.prefix(limit).map {
            .init(piece: $0.key, received: receivedBytes(of: $0.key), size: $0.value.size)
        }
    }

    /// How many sources have the piece; the lowest in each group of `group` pieces.
    func availability(group: Int) -> [Int] {
        stride(from: 0, to: availability.count, by: group).map { start in
            completeSources + (availability[start..<min(start + group, availability.count)].min() ?? 0)
        }
    }

    // MARK: Sources

    mutating func addSource(_ have: Bitfield) {
        if have.isComplete { completeSources += 1 } else { for piece in have.indexes { availability[piece] += 1 } }
    }

    /// The source has gained `piece`; `have` already includes it.
    mutating func sourceGained(_ piece: Int, _ have: Bitfield) {
        if have.isComplete {
            for index in have.indexes where index != piece { availability[index] -= 1 }
            completeSources += 1
        } else {
            availability[piece] += 1
        }
    }

    mutating func removeSource(_ source: SourceID, _ have: Bitfield) {
        if have.isComplete { completeSources -= 1 } else { for piece in have.indexes { availability[piece] -= 1 } }
        releaseAll(of: source)
        for piece in Array(excluded.keys) { excluded[piece]?.remove(source) }
        // A started piece that nobody can finish must not hold memory that others need.
        guard cachedBytes > 0, cachedBytes >= cacheLimit / 2, completeSources + webSeeds == 0 else { return }
        for piece in Array(partials.keys) where availability[piece] == 0 { restart(piece) }
    }

    // MARK: Requests

    /// Up to `count` blocks for this source to fetch.
    /// Of the pieces that could be started, one of `preferred` is, unless another has a higher priority.
    mutating func pick(for source: SourceID, have: Bitfield, count: Int, preferring preferred: [Int] = []) -> [BlockRequest] {
        var result: [BlockRequest] = []
        guard count > 0 else { return result }
        if openBlocks > 0 {
            // Finish what is started: highest priority, then oldest.
            let started = partials.filter { $0.value.open > 0 && have[$0.key] && mayUse($0.key, source) }
                .sorted { a, b in
                    let (first, second) = (priorities[a.key] ?? -1, priorities[b.key] ?? -1)
                    return first != second ? first > second : a.value.order < b.value.order
                }
            for (piece, _) in started {
                take(from: piece, source, count, &result)
                if result.count >= count { return result }
            }
        }
        while result.count < count, let piece = startPiece(for: source, have, preferred) { take(from: piece, source, count, &result) }
        if result.count < count, openBlocks == 0, waiting.isEmpty { endGame(source, have, count, &result) }
        return result
    }

    /// When everybody who has the piece failed at it, any of them may try again.
    private func isExcluded(_ piece: Int, _ source: SourceID) -> Bool {
        guard let failed = excluded[piece], failed.contains(source) else { return false }
        return failed.count < completeSources + webSeeds + availability[piece]
    }

    private func mayUse(_ piece: Int, _ source: SourceID) -> Bool {
        if isExcluded(piece, source) { return false }
        guard let partial = partials[piece], partial.isExclusive, let owner = partial.owner else { return true }
        return owner == source
    }

    private mutating func startPiece(for source: SourceID, _ have: Bitfield, _ preferred: [Int]) -> Int? {
        guard !waiting.isEmpty else { return nil }
        var candidates: [PieceCandidate] = []
        // No piece is larger; which one it will be is not known yet.
        let size = Int(geometry.pieceLength)
        guard let abandoned = room(for: size, source, have) else { return nil }
        candidates.reserveCapacity(min(waiting.setCount, have.setCount))
        waiting.forEachCommon(have) { piece in
            guard excluded.isEmpty || !isExcluded(piece, source) else { return }
            candidates.append(PieceCandidate(piece: piece, priority: priorities[piece] ?? 0, availability: availability[piece]))
        }
        guard !candidates.isEmpty else { return nil }
        if !preferred.isEmpty {
            let highest = candidates.reduce(-1) { max($0, $1.priority) }
            let suggested = candidates.filter { $0.priority == highest && preferred.contains($0.piece) }
            if !suggested.isEmpty { candidates = suggested }
        }
        let piece = strategy.select(from: candidates, verifiedCount: verified.setCount)
        guard waiting[piece] else { return nil }
        for piece in abandoned where cachedBytes > 0 && cachedBytes + size > cacheLimit { restart(piece) }
        waiting[piece] = false
        let count = geometry.blockCount(of: piece)
        counter += 1
        partials[piece] = Partial(blocks: [Block](repeating: Block(), count: count), missing: count, open: count, order: counter,
                                  size: geometry.size(of: piece), isExclusive: exclusive.contains(piece), owner: nil)
        openBlocks += count
        cachedBytes += geometry.size(of: piece)
        return piece
    }

    /// What has to be given up before a piece of this size may be started; nil if that is not enough. If
    /// the memory is full, these are started pieces that nobody works on and this source cannot continue,
    /// those with the least in them first. Otherwise whoever sends a block of each piece and then chokes
    /// would stop the others for good.
    private func room(for size: Int, _ source: SourceID, _ have: Bitfield) -> [Int]? {
        if cachedBytes == 0 || cachedBytes + size <= cacheLimit { return [] }
        let idle = partials.filter { piece, partial in
            !(have[piece] && mayUse(piece, source)) && partial.blocks.allSatisfy(\.requested.isEmpty)
        }
        let left = cachedBytes - idle.values.reduce(0) { $0 + $1.size }
        guard left == 0 || left + size <= cacheLimit else { return nil }
        return idle.sorted { ($1.value.missing, $0.value.order) < ($0.value.missing, $1.value.order) }.map(\.key)
    }

    private mutating func take(from piece: Int, _ source: SourceID, _ count: Int, _ result: inout [BlockRequest]) {
        guard var partial = partials.removeValue(forKey: piece) else { return }
        for index in partial.blocks.indices where result.count < count && partial.open > 0 {
            guard partial.blocks[index].data == nil, partial.blocks[index].requested.isEmpty else { continue }
            partial.blocks[index].requested = [source]
            partial.open -= 1
            openBlocks -= 1
            if partial.isExclusive { partial.owner = source }
            result.append(request(piece, index))
        }
        partials[piece] = partial
    }

    /// Every missing block has been requested: ask this source for some of them as well.
    private mutating func endGame(_ source: SourceID, _ have: Bitfield, _ count: Int, _ result: inout [BlockRequest]) {
        for piece in partials.keys.sorted() where have[piece] && mayUse(piece, source) && partials[piece]?.isExclusive == false {
            for index in partials[piece]!.blocks.indices {
                guard result.count < count else { return }
                let block = partials[piece]!.blocks[index]
                guard block.data == nil, !block.requested.contains(source), block.requested.count < 4 else { continue }
                partials[piece]!.blocks[index].requested.append(source)
                result.append(request(piece, index))
            }
        }
    }

    // MARK: Web seeds

    /// Whether there is anything a web seed could be asked for.
    var hasUnassigned: Bool { !waiting.isEmpty || !partials.isEmpty }

    /// A web seed takes whole pieces: first started ones that nobody works on or that no peer has, then a
    /// new one, best one that no peer has. Only then does it help with the pieces of others.
    mutating func claimPiece(for source: SourceID) -> [BlockRequest] {
        let whole = Bitfield(count: geometry.pieceCount, filled: true)
        let started = partials.filter { $0.value.open > 0 && mayUse($0.key, source) }.sorted {
            let (first, second) = (priorities[$0.key] ?? -1, priorities[$1.key] ?? -1)
            return first != second ? first > second : $0.value.order < $1.value.order
        }
        var result: [BlockRequest] = []
        if let orphan = started.first(where: { piece, partial in !hasPeer(piece) || partial.blocks.allSatisfy { $0.data != nil || $0.requested.isEmpty } }) {
            take(from: orphan.key, source, .max, &result)
        } else if let piece = startPiece(for: source, whole, waiting.indexes.filter { !hasPeer($0) }) {
            take(from: piece, source, .max, &result)
        } else if let shared = started.first {
            take(from: shared.key, source, .max, &result)
        } else if waiting.isEmpty, openBlocks == 0 {
            endGame(source, whole, .max, &result)
            // One piece at a time.
            let (first, all) = (result.first?.piece, result)
            for request in all where request.piece != first { release(request, of: source) }
            result.removeAll { $0.piece != first }
        }
        return result
    }

    private func hasPeer(_ piece: Int) -> Bool { completeSources + availability[piece] > 0 }

    /// Whether this source is still expected to send the block.
    func isAwaited(_ block: BlockRequest, from source: SourceID) -> Bool {
        guard let blocks = partials[block.piece]?.blocks, blocks.indices.contains(block.offset / PieceGeometry.blockSize) else { return false }
        let entry = blocks[block.offset / PieceGeometry.blockSize]
        return entry.data == nil && entry.requested.contains(source)
    }

    private func request(_ piece: Int, _ block: Int) -> BlockRequest {
        BlockRequest(piece: piece, offset: block * PieceGeometry.blockSize, length: geometry.blockSize(of: piece, block))
    }

    /// The source will not deliver this block.
    mutating func release(_ request: BlockRequest, of source: SourceID) {
        let index = request.offset / PieceGeometry.blockSize
        guard var partial = partials.removeValue(forKey: request.piece) else { return }
        defer { partials[request.piece] = partial }
        guard partial.blocks.indices.contains(index), let place = partial.blocks[index].requested.firstIndex(of: source) else { return }
        partial.blocks[index].requested.remove(at: place)
        if partial.blocks[index].requested.isEmpty, partial.blocks[index].data == nil {
            partial.open += 1
            openBlocks += 1
        }
    }

    /// The source refuses this block. True: the whole piece goes to others.
    mutating func reject(_ request: BlockRequest, of source: SourceID) -> Bool {
        guard let partial = partials[request.piece], partial.isExclusive, partial.owner == source else {
            release(request, of: source)
            return false
        }
        restart(request.piece)
        return true
    }

    /// The source is choking, stalled, or gone: everything it was asked for goes to others.
    mutating func releaseAll(of source: SourceID) {
        // An exclusive piece starts again, because mixed sources would prove nothing.
        for piece in partials.filter({ $0.value.isExclusive && $0.value.owner == source }).keys { restart(piece) }
        for (piece, partial) in partials {
            for (index, block) in partial.blocks.enumerated() where block.requested.contains(source) {
                release(request(piece, index), of: source)
            }
        }
    }

    /// Takes a block. The caller has checked that the source was asked for it.
    mutating func receive(_ block: BlockRequest, _ data: Data, from source: SourceID) -> Received {
        let index = block.offset / PieceGeometry.blockSize
        guard geometry.contains(block), block.offset % PieceGeometry.blockSize == 0, data.count == block.length,
              data.count == geometry.blockSize(of: block.piece, index), var partial = partials.removeValue(forKey: block.piece)
        else { return .unwanted }
        guard partial.blocks[index].data == nil, !partial.isExclusive || partial.owner == source else {
            partials[block.piece] = partial
            return .unwanted
        }
        if partial.blocks[index].requested.isEmpty {
            partial.open -= 1
            openBlocks -= 1
        }
        let others = partial.blocks[index].requested.filter { $0 != source }
        partial.blocks[index] = Block(data: data, supplier: source)
        partial.missing -= 1
        guard partial.missing == 0 else {
            partials[block.piece] = partial
            return .accepted(cancel: others, completed: nil)
        }
        settling.insert(block.piece)
        return .accepted(cancel: others, completed: CompletedPiece(
            piece: block.piece, parts: partial.blocks.compactMap(\.data), suppliers: partial.blocks.compactMap(\.supplier)))
    }

    // MARK: Results

    /// The piece was right and is on disk.
    mutating func pieceVerified(_ piece: Int) {
        guard settling.remove(piece) != nil else { return }
        cachedBytes -= geometry.size(of: piece)
        verified[piece] = true
        exclusive.remove(piece)
        excluded[piece] = nil
    }

    /// The piece was wrong. It is fetched again from one source, and not from `excluding`.
    mutating func pieceFailed(_ piece: Int, excluding source: SourceID?) {
        guard settling.remove(piece) != nil else { return }
        cachedBytes -= geometry.size(of: piece)
        exclusive.insert(piece)
        if let source { excluded[piece, default: []].insert(source) }
        if priorities[piece] != nil { waiting[piece] = true }
    }

    /// Some blocks of the piece were proven wrong; the others are kept. The wrong ones come from
    /// somebody else, if there is anybody.
    mutating func blocksFailed(_ completed: CompletedPiece, wrong: Set<Int>) {
        let piece = completed.piece
        guard settling.remove(piece) != nil else { return }
        for block in wrong { excluded[piece, default: []].insert(completed.suppliers[block]) }
        guard priorities[piece] != nil else {
            cachedBytes -= geometry.size(of: piece)
            return
        }
        counter += 1
        let blocks = completed.parts.indices.map { wrong.contains($0) ? Block() : Block(data: completed.parts[$0], supplier: completed.suppliers[$0]) }
        partials[piece] = Partial(blocks: blocks, missing: wrong.count, open: wrong.count, order: counter, size: geometry.size(of: piece), isExclusive: false)
        openBlocks += wrong.count
    }

    /// These are neither there nor wanted any longer.
    mutating func forget(_ pieces: [Int]) {
        for piece in pieces {
            verified[piece] = false
            priorities[piece] = nil
            waiting[piece] = false
        }
    }

    /// Forgets the blocks of a started piece.
    private mutating func restart(_ piece: Int) {
        guard let partial = partials.removeValue(forKey: piece) else { return }
        openBlocks -= partial.open
        cachedBytes -= partial.size
        if priorities[piece] != nil { waiting[piece] = true }
    }

    /// Applies a new selection. Pieces no longer wanted are dropped, also when partly fetched;
    /// returns those, so that their requests can be cancelled.
    mutating func setPriorities(_ new: [Int?]) -> Set<Int> {
        priorities = new
        for piece in 0..<geometry.pieceCount {
            waiting[piece] = new[piece] != nil && !verified[piece] && partials[piece] == nil && !settling.contains(piece)
        }
        let dropped = partials.keys.filter { new[$0] == nil }
        for piece in dropped { restart(piece) }
        return Set(dropped)
    }
}
