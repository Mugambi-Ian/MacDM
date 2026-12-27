import Foundation
import MacDMModels

/// Which pieces are there, for drawing and for saying.
struct PieceMap: Equatable, Sendable {
    struct Cell: Equatable, Sendable {
        enum State: Equatable, Sendable {
            case missing, partial, have, downloading, unwanted
            /// Missing, and no connected peer has it.
            case unavailable
        }
        var state: State
        /// Part of the cell's wanted pieces that is there, 0...1.
        var fraction: Double
    }

    var pieceCount = 0
    var have = 0
    var downloading = 0
    var missing = 0
    var unwanted = 0
    /// Neighbouring pieces were already joined by the sender, so the positions are approximate.
    var isApproximate = false
    var cells: [Cell] = []
    /// nil when nobody said.
    var availability: Availability?

    var piecesPerCell: Int { cells.isEmpty ? 0 : (pieceCount + cells.count - 1) / cells.count }

    /// Reads the runs of `JobProgress.segments`, which leave out pieces that nobody wants.
    /// Takes time in proportion to the runs and the cells, not to the pieces.
    init?(segments: [SegmentSnapshot], pieceCount: Int, pieceLength: Int64, cellLimit: Int) {
        guard pieceCount > 0, pieceLength > 0, cellLimit > 0, !segments.isEmpty else { return nil }
        let cellCount = min(cellLimit, pieceCount)
        var runs: [Run] = []
        runs.reserveCapacity(segments.count)
        var next = 0
        for segment in segments {
            // In the order of the runs, and clamped before any arithmetic: the offsets are not checked here.
            let start = max(0, segment.start)
            guard segment.end > start else { continue }
            let first = max(next, Int(clamping: start / pieceLength))
            let last = Int(clamping: (segment.end - 1) / pieceLength)
            let end = last < pieceCount ? last + 1 : pieceCount
            guard first < end else { continue }
            next = end
            let cursor = min(max(segment.cursor, start), segment.end)
            let fraction = segment.state == .complete ? 1 : Double(cursor - start) / Double(segment.end - start)
            let isSingle = end - first == 1
            if segment.state != .complete && !isSingle && (segment.state == .active || cursor > start) {
                isApproximate = true
            }
            runs.append(Run(first: first, end: end, fraction: fraction, isActive: segment.state == .active))
        }
        self.pieceCount = pieceCount
        var covered = 0
        var done = 0.0
        for run in runs {
            let count = run.end - run.first
            covered += count
            if run.isActive && count == 1 {
                downloading += 1
            } else {
                done += run.fraction * Double(count)
            }
        }
        have = min(covered - downloading, Int(done.rounded(.down)))
        missing = covered - downloading - have
        unwanted = pieceCount - covered
        cells = Self.cells(runs, pieceCount: pieceCount, cellCount: cellCount)
    }

    /// A finished download: every chosen file is there.
    init?(completed torrent: TorrentState, cellLimit: Int) {
        let pieceCount = torrent.pieceCount
        guard pieceCount > 0, torrent.pieceLength > 0, cellLimit > 0 else { return nil }
        let wanted = Self.wantedPieces(torrent, pieceCount: pieceCount) ?? [0..<pieceCount]
        self.pieceCount = pieceCount
        have = wanted.reduce(0) { $0 + $1.count }
        unwanted = pieceCount - have
        cells = Self.cells(wanted.map { Run(first: $0.lowerBound, end: $0.upperBound, fraction: 1, isActive: false) },
                           pieceCount: pieceCount, cellCount: min(cellLimit, pieceCount))
    }

    /// The torrent client's own account, piece by piece. `wanted` is in order and does not overlap; nil:
    /// not known, so every piece counts as wanted.
    init?(_ pieces: TorrentProgress.PieceMap, wanted: [Range<Int>]?, cellLimit: Int) {
        guard pieces.pieceCount > 0, cellLimit > 0 else { return nil }
        pieceCount = pieces.pieceCount
        let cellCount = min(cellLimit, pieceCount)
        let bits = Bits(pieces.verified)
        let wanted = wanted ?? [0..<pieceCount]
        let started = pieces.started.filter { $0.piece >= 0 && $0.piece < pieceCount && !pieces.isVerified($0.piece) }
            .sorted { $0.piece < $1.piece }
        let availability = pieces.availability
        let group = max(1, pieces.availabilityGroup)

        cells.reserveCapacity(cellCount)
        var range = 0
        var next = 0
        var open = 0
        for cell in 0..<cellCount {
            let first = cell * pieceCount / cellCount
            let end = (cell + 1) * pieceCount / cellCount
            let verified = bits.count(first..<end)
            var needed = 0
            while range < wanted.count && wanted[range].upperBound <= first { range += 1 }
            var at = range
            while at < wanted.count && wanted[at].lowerBound < end {
                let part = max(first, wanted[at].lowerBound)..<min(end, wanted[at].upperBound)
                needed += part.count - bits.count(part)
                at += 1
            }
            var received = 0.0
            var active = 0
            while next < started.count && started[next].piece < end {
                received += min(1, max(0, Double(started[next].received) / Double(max(1, started[next].size))))
                active += 1
                next += 1
            }
            open += active
            have += verified
            // A piece under way that nobody wants any more still counts as one of the cell.
            needed = max(needed, active)
            missing += needed - active
            let covered = verified + needed
            unwanted += end - first - covered
            let fraction = covered > 0 ? (Double(verified) + received) / Double(covered) : 0
            var state: Cell.State = if covered == 0 { .unwanted }
            else if active > 0 { .downloading }
            else if needed == 0 { .have }
            else if verified == 0 { .missing }
            else { .partial }
            if needed > active, !availability.isEmpty {
                let groups = (first / group)...max(first / group, (end - 1) / group)
                let lowest = groups.compactMap { availability.indices.contains($0) ? availability[$0] : nil }.min()
                // Where a group is larger than the cell this may be a neighbour's, so it is not said of a cell.
                if lowest == 0, group == 1 { state = verified == 0 && active == 0 ? .unavailable : state }
            }
            cells.append(Cell(state: state, fraction: fraction))
        }
        downloading = open
        self.availability = Availability(pieces, bits: bits, wanted: wanted)
    }

    /// The pieces that the chosen files touch. Files follow one another, or each begins with a new piece,
    /// as in version 2 and where padding was put between them. nil: neither fits, so it is not known.
    static func wantedPieces(_ torrent: TorrentState, pieceCount: Int) -> [Range<Int>]? {
        let files = torrent.files, pieceLength = torrent.pieceLength
        guard pieceCount > 0, pieceLength > 0, !files.isEmpty else { return nil }
        guard files.contains(where: { !$0.wanted }) else { return [0..<pieceCount] }
        var total: Int64 = 0
        var aligned: Int64 = 0
        for file in files {
            let length = max(0, file.length)
            let (sum, overflow) = total.addingReportingOverflow(length)
            if overflow { return nil }
            total = sum
            // Smaller than the sum, so it cannot overflow either.
            aligned += length / pieceLength + (length % pieceLength > 0 ? 1 : 0)
        }
        let isContiguous = total / pieceLength + (total % pieceLength > 0 ? 1 : 0) == Int64(pieceCount)
        let isVersion2 = torrent.metaVersion == .v2 || torrent.metaVersion == .hybrid
        let isAligned = aligned == Int64(pieceCount) && (isVersion2 || !isContiguous)
        guard isAligned || isContiguous else { return nil }
        var result: [Range<Int>] = []
        var offset: Int64 = 0
        for file in files where file.length > 0 {
            let first = isAligned ? offset : offset / pieceLength
            let end = isAligned ? offset + (file.length - 1) / pieceLength + 1 : (offset + file.length - 1) / pieceLength + 1
            offset = isAligned ? end : offset + file.length
            guard file.wanted else { continue }
            if let last = result.last, Int(first) <= last.upperBound {
                result[result.count - 1] = last.lowerBound..<max(last.upperBound, Int(end))
            } else {
                result.append(Int(first)..<Int(end))
            }
        }
        return result
    }

    /// How many connected peers have the pieces, for a bar over the whole torrent.
    struct Availability: Equatable, Sendable {
        /// The lowest number in each part, in order.
        var parts: [Int]
        /// Wanted and missing pieces that no connected peer has. nil: too many pieces to tell one by one.
        var nowhere: Int?

        static let maximumParts = 200

        init?(_ pieces: TorrentProgress.PieceMap, bits: Bits, wanted: [Range<Int>]) {
            guard !pieces.availability.isEmpty else { return nil }
            let count = min(Self.maximumParts, pieces.availability.count)
            parts = (0..<count).map { part in
                let first = part * pieces.availability.count / count
                let end = (part + 1) * pieces.availability.count / count
                return pieces.availability[first..<end].min() ?? 0
            }
            guard pieces.availabilityGroup == 1 else { return }
            nowhere = wanted.reduce(0) { sum, range in
                sum + range.count { pieces.availability.indices.contains($0) && pieces.availability[$0] == 0 && bits.count($0..<($0 + 1)) == 0 }
            }
        }

        var summary: String {
            let lowest = parts.min() ?? 0, highest = parts.max() ?? 0
            let spread = lowest == highest ? String(localized: "Each piece is at \(lowest) connected peers")
                : String(localized: "Pieces are at \(lowest) to \(highest) connected peers")
            guard let nowhere, nowhere > 0 else { return spread }
            return [spread, String(localized: "\(nowhere) missing pieces are at none of them")].joined(separator: ". ")
        }
    }

    /// Set bits, the first in the highest place of the first byte.
    struct Bits {
        private let bytes: [UInt8]
        init(_ data: Data) { bytes = [UInt8](data) }

        func count(_ range: Range<Int>) -> Int {
            let range = range.clamped(to: 0..<(bytes.count * 8))
            guard !range.isEmpty else { return 0 }
            let first = range.lowerBound / 8, last = (range.upperBound - 1) / 8
            let head = UInt8(0xFF) >> UInt8(range.lowerBound % 8)
            let tail = UInt8(0xFF) << UInt8(7 - (range.upperBound - 1) % 8)
            if first == last { return (bytes[first] & head & tail).nonzeroBitCount }
            var sum = (bytes[first] & head).nonzeroBitCount + (bytes[last] & tail).nonzeroBitCount
            for index in (first + 1)..<last { sum += bytes[index].nonzeroBitCount }
            return sum
        }
    }

    private struct Run {
        var first: Int
        var end: Int
        var fraction: Double
        var isActive: Bool
    }

    /// `runs` are in order and do not overlap.
    private static func cells(_ runs: [Run], pieceCount: Int, cellCount: Int) -> [Cell] {
        var cells: [Cell] = []
        cells.reserveCapacity(cellCount)
        var index = 0
        for cell in 0..<cellCount {
            let first = cell * pieceCount / cellCount
            let end = (cell + 1) * pieceCount / cellCount
            while index < runs.count && runs[index].end <= first { index += 1 }
            var covered = 0
            var done = 0.0
            var isActive = false
            var at = index
            while at < runs.count && runs[at].first < end {
                let overlap = min(end, runs[at].end) - max(first, runs[at].first)
                covered += overlap
                done += runs[at].fraction * Double(overlap)
                if runs[at].isActive { isActive = true }
                at += 1
            }
            let fraction = covered > 0 ? done / Double(covered) : 0
            let state: Cell.State = if covered == 0 { .unwanted }
            else if isActive { .downloading }
            else if fraction >= 1 { .have }
            else if fraction <= 0 { .missing }
            else { .partial }
            cells.append(Cell(state: state, fraction: fraction))
        }
        return cells
    }

    /// For VoiceOver and for those who would rather read.
    var summary: String {
        var parts = [String(localized: "\(have) of \(pieceCount) pieces downloaded")]
        if downloading > 0 { parts.append(String(localized: "\(downloading) downloading")) }
        if missing > 0 { parts.append(String(localized: "\(missing) missing")) }
        if unwanted > 0 { parts.append(String(localized: "\(unwanted) not wanted")) }
        return parts.formatted(.list(type: .and, width: .narrow))
    }
}

/// How many cells fit, and how large they are.
struct PieceMapLayout: Equatable, Sendable {
    static let smallest = 8.0
    static let largest = 24.0
    /// More than this cannot be told apart, and drawing is bounded by it.
    static let maximumCells = 4_096

    var side: Double
    var columns: Int
    var cellLimit: Int

    init(pieceCount: Int, width: Double, height: Double) {
        let width = width.isFinite ? max(Self.smallest, width) : Self.smallest
        let height = height.isFinite ? max(Self.smallest, height) : Self.smallest
        let ideal = (width * height / Double(max(1, pieceCount))).squareRoot()
        side = min(Self.largest, max(Self.smallest, ideal.rounded(.down)))
        columns = max(1, Int(width / side))
        // Shrink until every piece has a cell, where the smallest cell allows it.
        while side > Self.smallest && columns * Int(height / side) < pieceCount {
            side -= 1
            columns = max(1, Int(width / side))
        }
        cellLimit = min(Self.maximumCells, columns * max(1, Int(height / side)))
    }
}
