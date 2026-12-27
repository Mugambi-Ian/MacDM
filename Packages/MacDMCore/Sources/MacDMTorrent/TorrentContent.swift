import Foundation
import MacDMModels

/// What a session knows once it has the metadata: pieces, files, and which of them are done.
struct TorrentContent {
    private(set) var metainfo: Metainfo
    let geometry: PieceGeometry
    private(set) var verifier: any PieceVerifying
    /// nil for version 1.
    let map: Version2Map?
    var storage: TorrentStorage
    var picker: PiecePicker
    /// As in `TorrentState.files`.
    private(set) var files: [TorrentFile]
    /// Path of the partial or final file or folder.
    var path: String
    /// The files are in their final place.
    var isFinished: Bool
    /// Verified bytes of wanted files.
    private(set) var received: Int64 = 0
    /// Size of the wanted files.
    private(set) var wantedTotal: Int64 = 0
    private var isWantedFile: [Bool] = []

    init(metainfo: Metainfo, files: [TorrentFile], storage: TorrentStorage, path: String, isFinished: Bool,
         strategy: any PieceSelecting) {
        self.metainfo = metainfo
        geometry = PieceGeometry(metainfo)
        map = metainfo.version2Map
        verifier = Self.verifier(metainfo, map, geometry)
        self.storage = storage
        self.files = files
        self.path = path
        self.isFinished = isFinished
        picker = PiecePicker(geometry: geometry, verified: Bitfield(count: metainfo.pieceCount),
                             priorities: Self.priorities(metainfo, geometry, files), strategy: strategy)
        recount()
    }

    private static func verifier(_ metainfo: Metainfo, _ map: Version2Map?, _ geometry: PieceGeometry) -> any PieceVerifying {
        guard let v2 = metainfo.v2, let map else { return SHA1PieceVerifier(hashes: metainfo.pieceHashes) }
        return MerklePieceVerifier(metainfo, v2, map, geometry)
    }

    /// The piece hashes of a file have arrived and are right.
    mutating func addLayer(_ hashes: [Hash32], root: Hash32) {
        metainfo.addLayer(hashes, root: root)
        verifier = Self.verifier(metainfo, map, geometry)
    }

    /// The selection of a job, checked against the torrent. Everything is wanted when the job has
    /// no list, or one that belongs to something else.
    static func selection(_ metainfo: Metainfo, saved: [TorrentFile]?) -> [TorrentFile] {
        var files = metainfo.state().files
        guard let saved, saved.count == files.count else { return files }
        for index in files.indices {
            files[index].wanted = saved[index].wanted
            files[index].priority = min(max(saved[index].priority, -1), 1)
        }
        // Renamed files. All of them or none, so that no two can end up in one place.
        let names = saved.map(\.path)
        if !metainfo.isSingleFile, names.allSatisfy(isSafe), Set(names.map(FileLayout.key)).count == names.count {
            for index in files.indices { files[index].path = names[index] }
        }
        return files
    }

    /// Whether a path from a saved list could have been made by MacDM.
    static func isSafe(_ path: [String]) -> Bool {
        !path.isEmpty && path.allSatisfy { part in
            !part.isEmpty && part != "." && part != ".." && part.utf8.count <= 255 && !part.utf8.contains { $0 == 0 || $0 == UInt8(ascii: "/") }
        }
    }

    /// One entry per file of the metainfo.
    static func wanted(_ metainfo: Metainfo, _ files: [TorrentFile]) -> [Bool] {
        var result = [Bool](repeating: false, count: metainfo.files.count)
        for (index, file) in zip(metainfo.visibleFiles, files) { result[index] = file.wanted }
        return result
    }

    private static func priorities(_ metainfo: Metainfo, _ geometry: PieceGeometry, _ files: [TorrentFile]) -> [Int?] {
        var result = [Int?](repeating: nil, count: metainfo.pieceCount)
        for (index, file) in zip(metainfo.visibleFiles, files) where file.wanted {
            for piece in geometry.pieces(ofFile: index).map(Array.init) ?? [] { result[piece] = max(result[piece] ?? -1, file.priority) }
        }
        return result
    }

    mutating func setVerified(_ verified: Bitfield, strategy: any PieceSelecting) {
        picker = PiecePicker(geometry: geometry, verified: verified, priorities: Self.priorities(metainfo, geometry, files), strategy: strategy)
        recount()
    }

    /// Returns the pieces whose requests no longer matter.
    mutating func select(_ files: [TorrentFile]) -> Set<Int> {
        self.files = files
        let dropped = picker.setPriorities(Self.priorities(metainfo, geometry, files))
        recount()
        return dropped
    }

    mutating func setPath(_ path: [String], ofFile index: Int) { files[index].path = path }

    /// The data of these pieces is not all there, and is not wanted: it belonged to files that were left
    /// out, and went with the pads.
    mutating func forget(_ pieces: [Int]) {
        guard !pieces.isEmpty else { return }
        picker.forget(pieces)
        recount()
    }

    private mutating func recount() {
        isWantedFile = Self.wanted(metainfo, files)
        wantedTotal = files.reduce(0) { $0 + ($1.wanted ? $1.length : 0) }
        received = picker.verified.indexes.reduce(0) { $0 + wantedBytes(in: $1) }
    }

    mutating func pieceVerified(_ piece: Int) {
        picker.pieceVerified(piece)
        received += wantedBytes(in: piece)
    }

    private func wantedBytes(in piece: Int) -> Int64 {
        geometry.spans(offset: geometry.offset(of: piece), length: geometry.size(of: piece))
            .reduce(0) { $0 + (isWantedFile[$1.file] ? Int64($1.length) : 0) }
    }

    /// Files of the metainfo whose every piece is verified.
    var completeFiles: Set<Int> {
        Set(metainfo.files.indices.filter { index in
            geometry.pieces(ofFile: index)?.allSatisfy { picker.verified[$0] } ?? false
        })
    }

    var fileProgress: [TorrentProgress.FileProgress] {
        metainfo.visibleFiles.map { index in
            let file = metainfo.files[index]
            let verified = (geometry.pieces(ofFile: index).map(Array.init) ?? []).reduce(Int64(0)) { sum, piece in
                guard picker.verified[piece] else { return sum }
                let start = max(geometry.offset(of: piece), file.offset)
                let end = min(geometry.offset(of: piece) + Int64(geometry.size(of: piece)), file.offset + file.length)
                return sum + end - start
            }
            return TorrentProgress.FileProgress(received: verified, length: file.length)
        }
    }

    var pieceMap: TorrentProgress.PieceMap {
        let (count, limit) = (geometry.pieceCount, TorrentProgress.PieceMap.maximumAvailability)
        let group = max(1, (count + limit - 1) / limit)
        return .init(pieceCount: count, verified: picker.verified.data, started: picker.startedPieces(limit: TorrentProgress.PieceMap.maximumStarted),
                     availability: picker.availability(group: group), availabilityGroup: group)
    }

    /// Runs of pieces in the same state, at most `limit`. Pieces nobody wants are left out.
    func pieceRuns(limit: Int = 500) -> [SegmentSnapshot] {
        let started = Set(picker.startedPieces)
        var runs: [SegmentSnapshot] = []
        // Padding is left out, so that positions fit the sizes shown.
        var end: Int64 = 0
        for piece in 0..<geometry.pieceCount {
            let start = end
            end += Int64(geometry.size(of: piece))
            let state: SegmentState
            var cursor = start
            if picker.verified[piece] {
                state = .complete
                cursor = end
            } else if !picker.isNeeded(piece) {
                continue
            } else if started.contains(piece) {
                state = .active
                cursor = start + Int64(picker.receivedBytes(of: piece))
            } else {
                state = .unassigned
            }
            if let last = runs.last, last.state == state, last.end == start, state != .active {
                runs[runs.count - 1].end = end
                runs[runs.count - 1].cursor = state == .complete ? end : last.cursor
            } else {
                runs.append(SegmentSnapshot(start: start, end: end, cursor: cursor, state: state))
            }
        }
        guard runs.count > limit else { return runs }
        // Too many to draw: join neighbours and show how much of each group is there.
        let group = (runs.count + limit - 1) / limit
        return stride(from: 0, to: runs.count, by: group).map { first in
            let part = runs[first..<min(first + group, runs.count)]
            let done = part.reduce(0) { $0 + $1.cursor - $1.start }
            let start = part[part.startIndex].start
            let end = part[part.endIndex - 1].end
            let isWhole = part.allSatisfy { $0.state == .complete }
            return SegmentSnapshot(start: start, end: end, cursor: isWhole ? end : start + done,
                                   state: isWhole ? .complete : part.contains { $0.state == .active } ? .active : .unassigned)
        }
    }
}
