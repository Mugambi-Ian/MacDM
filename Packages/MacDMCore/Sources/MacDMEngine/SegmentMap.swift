import MacDMModels

/// The byte ranges of one job and who is fetching each (spec/01 sections 4 and 5). A pure value:
/// `JobRunner` keeps it under the job lock.
struct SegmentMap: Sendable {
    typealias EntryID = Int
    typealias ConnectionID = Int

    struct Entry: Sendable {
        let id: EntryID
        var segment: Segment
        var owner: ConnectionID?
        /// End of the `pwrite` in progress. A split never goes below it, so two connections never
        /// write the same byte.
        var reservedEnd: Int64?

        /// The first byte that is neither written nor about to be.
        var frontier: Int64 { max(segment.cursor, reservedEnd ?? 0) }
        var splittable: Int64 { segment.end - frontier }
    }

    static let alignment: Int64 = 64 * 1024
    static let minimumInitialSegment: Int64 = 1024 * 1024
    static let singleSegmentBelow: Int64 = 2 * 1024 * 1024
    /// `end` of the only segment while the length is unknown.
    static let unknownEnd = Int64.max

    private(set) var entries: [Entry]
    private(set) var total: Int64?
    private(set) var received: Int64
    private var nextID: Int
    /// False for a source without ranges: its single stream can never be divided.
    private let allowsSplits: Bool

    // MARK: Making one

    /// `segments` must have passed `Segment.validate`.
    init(segments: [Segment], total: Int64?, allowsSplits: Bool = true) {
        self.allowsSplits = allowsSplits && total != nil
        entries = segments.enumerated().map { Entry(id: $0.offset, segment: $0.element, owner: nil, reservedEnd: nil) }
        nextID = entries.count
        received = segments.reduce(0) { $0 + $1.received }
        self.total = total
        checkInvariants()
    }

    /// The initial plan of section 4.2. `connections` is ignored for a source without ranges.
    static func plan(total: Int64?, isRanged: Bool, connections: Int) -> SegmentMap {
        guard let total else { return SegmentMap(segments: [Segment(start: 0, end: unknownEnd)], total: nil, allowsSplits: false) }
        guard isRanged, total >= singleSegmentBelow else {
            return SegmentMap(segments: [Segment(start: 0, end: total)], total: total, allowsSplits: isRanged)
        }
        let count = max(1, min(Int64(connections), total / minimumInitialSegment))
        var bounds = (0..<count).map { alignDown(total / count * $0) }
        bounds.append(total)
        return SegmentMap(segments: zip(bounds, bounds.dropFirst()).map { Segment(start: $0, end: $1) }, total: total)
    }

    static func alignDown(_ offset: Int64) -> Int64 { offset / alignment * alignment }

    // MARK: Reading

    var isComplete: Bool { total != nil && entries.allSatisfy(\.segment.isComplete) }

    func entry(_ id: EntryID) -> Entry? { entries.first { $0.id == id } }

    /// Whether `claim` would succeed.
    func hasWork(minSplit: Int64) -> Bool {
        entries.contains { $0.owner == nil ? !$0.segment.isComplete : allowsSplits && $0.splittable >= 2 * minSplit }
    }

    /// Segments for the resume sidecar: complete neighbours are merged.
    var snapshot: [Segment] {
        var result: [Segment] = []
        for entry in entries {
            if entry.segment.isComplete, let last = result.last, last.isComplete {
                result[result.count - 1].end = entry.segment.end
                result[result.count - 1].cursor = entry.segment.end
            } else {
                result.append(entry.segment)
            }
        }
        return result
    }

    // MARK: Assigning

    /// Work for an idle connection: an unassigned segment, or else the back half of the largest one.
    mutating func claim(for connection: ConnectionID, source: Int, minSplit: Int64) -> Entry? {
        let free = entries.indices.filter { entries[$0].owner == nil && !entries[$0].segment.isComplete }
            .max { entries[$0].segment.remaining < entries[$1].segment.remaining }
        if let free {
            entries[free].owner = connection
            entries[free].segment.sourceIndex = source
            return entries[free]
        }
        guard allowsSplits, let victim = entries.indices.max(by: { entries[$0].splittable < entries[$1].splittable }),
              entries[victim].splittable >= 2 * minSplit else { return nil }
        let old = entries[victim]
        let middle = Self.alignDown(old.frontier + old.splittable / 2)
        guard middle > old.frontier, middle < old.segment.end else { return nil }
        entries[victim].segment.end = middle
        let new = Entry(id: nextID, segment: Segment(start: middle, end: old.segment.end, sourceIndex: source),
                        owner: connection, reservedEnd: nil)
        nextID += 1
        entries.insert(new, at: victim + 1)
        checkInvariants()
        return new
    }

    /// Puts what is left of a segment back into the pool.
    mutating func release(_ id: EntryID, by connection: ConnectionID) {
        guard let index = index(id, connection) else { return }
        entries[index].owner = nil
        entries[index].reservedEnd = nil
        merge(around: index)
    }

    /// Finished neighbours from the same source become one entry: with many connections the list
    /// would otherwise grow with every split, and every write looks through it.
    private mutating func merge(around index: Int) {
        func joins(_ first: Entry, _ second: Entry) -> Bool {
            first.owner == nil && second.owner == nil && first.segment.isComplete && second.segment.isComplete
                && first.segment.sourceIndex == second.segment.sourceIndex && first.segment.end == second.segment.start
        }
        var index = index
        if index > 0, joins(entries[index - 1], entries[index]) { index -= 1 }
        while index + 1 < entries.count, joins(entries[index], entries[index + 1]) {
            entries[index].segment.end = entries[index + 1].segment.end
            entries[index].segment.cursor = entries[index + 1].segment.end
            entries.remove(at: index + 1)
        }
    }

    // MARK: Writing

    /// Where the next `count` received bytes go, clamped to the segment's present end. A count of 0
    /// means the segment is complete; nil means the connection no longer owns it.
    mutating func beginWrite(_ id: EntryID, by connection: ConnectionID, count: Int) -> (offset: Int64, count: Int)? {
        guard let index = index(id, connection), entries[index].reservedEnd == nil else { return nil }
        let segment = entries[index].segment
        let count = Int(min(Int64(count), segment.remaining))
        if count > 0 { entries[index].reservedEnd = segment.cursor + Int64(count) }
        return (segment.cursor, count)
    }

    /// Call only after `pwrite` returned. `count` is what it wrote. Returns whether the segment is complete.
    @discardableResult
    mutating func endWrite(_ id: EntryID, by connection: ConnectionID, count: Int) -> Bool {
        guard let index = index(id, connection), let reserved = entries[index].reservedEnd else { return false }
        entries[index].reservedEnd = nil
        let advanced = min(Int64(count), reserved - entries[index].segment.cursor)
        entries[index].segment.cursor += advanced
        received += advanced
        checkInvariants()
        return entries[index].segment.isComplete
    }

    // MARK: Without ranges

    /// The single stream starts again from the first byte, unless it is in progress or complete.
    mutating func restartStream() {
        guard entries.count == 1, entries[0].owner == nil, !entries[0].segment.isComplete else { return }
        entries[0].segment.cursor = 0
        received = 0
    }

    /// The stream of unknown length ended: what has been written is the whole file.
    mutating func endStream() {
        guard total == nil, entries.count == 1 else { return }
        total = entries[0].segment.cursor
        entries[0].segment.end = entries[0].segment.cursor
    }

    // MARK: -

    private func index(_ id: EntryID, _ connection: ConnectionID) -> Int? {
        entries.firstIndex { $0.id == id && $0.owner == connection }
    }

    private func checkInvariants() {
        #if DEBUG
        do { try Segment.validate(entries.map(\.segment), total: total) } catch { fatalError("segment invariant broken: \(error)") }
        #endif
    }
}
