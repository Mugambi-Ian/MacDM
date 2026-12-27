import Foundation
import MacDMModels

/// Which pieces are done, being fetched, or still wanted, and what that means for progress. A pure
/// value owned by `MediaRun`.
struct PieceBook: Sendable {
    struct Reference: Sendable, Hashable {
        var track: Int
        var piece: Int
    }

    enum Phase: Sendable, Equatable { case waiting, active, done }

    private struct Track: Sendable {
        var plan: TrackPlan
        var phases: [Phase]
        /// Known for ranges and for finished pieces.
        var sizes: [Int64?]
        /// First piece that may still be waiting.
        var next = 0
        /// Tries that ended in a broken or invalid reply, by piece.
        var faults: [Int: Int] = [:]
        var knownSum: Int64 = 0
        var knownCount = 0

        /// Expected size of a piece that nothing is known about.
        var average: Int64? {
            if knownCount > 0 { return knownSum / Int64(knownCount) }
            let seconds = plan.pieces.reduce(0) { $0 + $1.duration }
            guard !plan.pieces.isEmpty else { return nil }
            switch plan.kind {
            case .video: return plan.bitrate.map { Int64(Double($0) / 8 * seconds / Double(plan.pieces.count)) }
            // 128 kbit/s is the usual rate of a sound track.
            case .audio: return Int64(Double(plan.bitrate ?? 128_000) / 8 * seconds / Double(plan.pieces.count))
            case .subtitle: return 1000
            }
        }
    }

    private var tracks: [Track]
    private(set) var remaining: Int
    private(set) var received: Int64

    /// `sizes` are the finished pieces by track, nil for the others.
    init(plan: MediaPlan, sizes: [[Int64?]]) {
        tracks = zip(plan.tracks, sizes).map { track, sizes in
            var result = Track(plan: track, phases: sizes.map { $0 == nil ? .waiting : .done }, sizes: sizes)
            for (index, piece) in track.pieces.enumerated() {
                if result.sizes[index] == nil { result.sizes[index] = piece.range.map { $0.upperBound - $0.lowerBound } }
                if let size = result.sizes[index] {
                    result.knownSum += size
                    result.knownCount += 1
                }
            }
            return result
        }
        remaining = sizes.joined().count { $0 == nil }
        received = sizes.joined().reduce(0) { $0 + ($1 ?? 0) }
    }

    var isComplete: Bool { remaining == 0 }
    var hasWaiting: Bool { tracks.contains { track in track.phases[track.next...].contains(.waiting) } }
    /// Pieces small enough that their number says more about speed than their bytes.
    var hasSmallPieces: Bool {
        let count = tracks.reduce(0) { $0 + $1.knownCount }
        return count > 0 && tracks.reduce(0) { $0 + $1.knownSum } / Int64(count) < 1 << 20
    }

    func piece(_ reference: Reference) -> PiecePlan { tracks[reference.track].plan.pieces[reference.piece] }
    func track(_ reference: Reference) -> TrackPlan { tracks[reference.track].plan }

    /// The next piece, from the track that is furthest behind, so that all end at about the same time.
    mutating func claim() -> Reference? {
        var best: (reference: Reference, position: Double)?
        for index in tracks.indices {
            while tracks[index].next < tracks[index].phases.count, tracks[index].phases[tracks[index].next] == .done { tracks[index].next += 1 }
            guard let piece = tracks[index].phases[tracks[index].next...].firstIndex(of: .waiting) else { continue }
            let position = Double(piece) / Double(tracks[index].phases.count)
            if position < best?.position ?? .infinity { best = (Reference(track: index, piece: piece), position) }
        }
        guard let reference = best?.reference else { return nil }
        tracks[reference.track].phases[reference.piece] = .active
        return reference
    }

    mutating func finish(_ reference: Reference, size: Int64) {
        guard tracks[reference.track].phases[reference.piece] != .done else { return }
        tracks[reference.track].phases[reference.piece] = .done
        tracks[reference.track].faults[reference.piece] = nil
        if let known = tracks[reference.track].sizes[reference.piece] {
            tracks[reference.track].knownSum += size - known
        } else {
            tracks[reference.track].knownSum += size
            tracks[reference.track].knownCount += 1
        }
        tracks[reference.track].sizes[reference.piece] = size
        remaining -= 1
        received += size
    }

    mutating func giveBack(_ reference: Reference) {
        tracks[reference.track].phases[reference.piece] = .waiting
        tracks[reference.track].next = min(tracks[reference.track].next, reference.piece)
    }

    /// Returns how often this piece has now come back broken.
    mutating func fault(_ reference: Reference) -> Int {
        tracks[reference.track].faults[reference.piece, default: 0] += 1
        return tracks[reference.track].faults[reference.piece] ?? 0
    }

    /// New addresses for the same pieces. False when the stream is not the same any more.
    mutating func renew(_ plan: MediaPlan) -> Bool {
        guard plan.tracks.count == tracks.count, zip(plan.tracks, tracks).allSatisfy({ new, old in
            new.id == old.plan.id && new.kind == old.plan.kind && new.mediaSequence == old.plan.mediaSequence && new.pieces.map(\.file) == old.plan.pieces.map(\.file)
        }) else { return false }
        for index in tracks.indices { tracks[index].plan.pieces = plan.tracks[index].pieces }
        return true
    }

    /// Finished and known sizes, plus averages for the rest; nil when nothing can be said yet.
    var total: Int64? {
        var sum: Int64 = 0
        for track in tracks {
            let unknown = track.phases.count - track.knownCount
            if unknown > 0 {
                guard let average = track.average else { return nil }
                sum += average * Int64(unknown)
            }
            sum += track.knownSum
        }
        return max(sum, received)
    }

    func states() -> [MediaTrackState] {
        tracks.map { track in
            MediaTrackState(id: track.plan.id, kind: track.plan.kind, mediaSequence: track.plan.mediaSequence,
                            pieces: track.plan.pieces.indices.map { index in
                                let isDone = track.phases[index] == .done
                                return MediaPieceState(file: track.plan.pieces[index].file, isDone: isDone, size: isDone ? track.sizes[index] : nil)
                            })
        }
    }

    /// Pieces laid out by expected size, neighbours in the same state joined. `partial` is what the
    /// pieces being fetched have received so far.
    func snapshots(partial: [Reference: Int64]) -> [SegmentSnapshot] {
        var result: [SegmentSnapshot] = []
        var position: Int64 = 0
        for (trackIndex, track) in tracks.enumerated() {
            let average = track.average ?? 1
            for index in track.phases.indices {
                let size = max(0, track.sizes[index] ?? average)
                let end = position + size
                let phase = track.phases[index]
                let state: SegmentState = switch phase {
                case .waiting: .unassigned
                case .active: .active
                case .done: .complete
                }
                let done = phase == .done ? size : min(size, partial[Reference(track: trackIndex, piece: index)] ?? 0)
                if let last = result.last, last.state == state, state == .complete || state == .unassigned {
                    result[result.count - 1].end = end
                    result[result.count - 1].cursor = state == .complete ? end : last.start
                } else {
                    result.append(SegmentSnapshot(start: position, end: end, cursor: position + done, state: state))
                }
                position = end
            }
        }
        return result
    }
}
