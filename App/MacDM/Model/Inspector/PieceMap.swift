import Foundation
import MacDMModels

/// Which pieces are there, for drawing and for saying.
struct PieceMap: Equatable, Sendable {
    struct Cell: Equatable, Sendable {
        enum State: Equatable, Sendable { case missing, partial, have, downloading, unwanted }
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
    init?(completed pieceCount: Int, pieceLength: Int64, files: [TorrentFile], cellLimit: Int) {
        guard pieceCount > 0, pieceLength > 0, cellLimit > 0 else { return nil }
        var segments: [SegmentSnapshot] = []
        // Where the files lie is only known without padding files between them.
        var total: Int64 = 0
        for file in files {
            let (sum, overflow) = total.addingReportingOverflow(max(0, file.length))
            total = overflow ? .max : sum
        }
        let (size, overflow) = Int64(pieceCount).multipliedReportingOverflow(by: pieceLength)
        let end = overflow ? .max : size
        let isLaidOut = !overflow && total < .max && total > end - pieceLength && total <= end
        if isLaidOut, files.contains(where: { !$0.wanted }) {
            var offset: Int64 = 0
            for file in files {
                // Cannot overflow: the sum of the lengths was checked against the size of the pieces.
                defer { offset += max(0, file.length) }
                guard file.wanted, file.length > 0 else { continue }
                let first = offset / pieceLength * pieceLength
                let (last, tooFar) = ((offset + file.length - 1) / pieceLength + 1).multipliedReportingOverflow(by: pieceLength)
                if tooFar { return nil }
                if let previous = segments.last, first <= previous.end {
                    segments[segments.count - 1].end = max(previous.end, last)
                    segments[segments.count - 1].cursor = segments[segments.count - 1].end
                } else {
                    segments.append(SegmentSnapshot(start: first, end: last, cursor: last, state: .complete))
                }
            }
        } else {
            segments = [SegmentSnapshot(start: 0, end: end, cursor: end, state: .complete)]
        }
        self.init(segments: segments, pieceCount: pieceCount, pieceLength: pieceLength, cellLimit: cellLimit)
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
