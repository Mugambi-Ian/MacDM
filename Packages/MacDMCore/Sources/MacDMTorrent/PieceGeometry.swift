import Foundation

/// Where pieces and blocks lie in the torrent and in its files.
struct PieceGeometry: Sendable, Equatable {
    static let blockSize = 16 * 1024

    /// Part of one file.
    struct Span: Sendable, Equatable {
        var file: Int
        var fileOffset: Int64
        var length: Int
    }

    let files: [Metainfo.File]
    let pieceLength: Int64
    let pieceCount: Int
    let totalLength: Int64
    /// Sizes without padding of the pieces at the end of a file (version 2 and hybrid torrents), where
    /// they are shorter.
    private let shortPieces: [Int: Int]
    /// Padding can be asked for: peers may know only the version 1 part.
    private let servesPadding: Bool

    init(_ metainfo: Metainfo) {
        files = metainfo.files
        pieceLength = metainfo.pieceLength
        pieceCount = metainfo.pieceCount
        totalLength = metainfo.totalLength
        servesPadding = metainfo.isHybrid
        var short: [Int: Int] = [:]
        for file in metainfo.version2Map?.files ?? [] {
            let rest = Int(metainfo.files[file.index].length % metainfo.pieceLength)
            if rest > 0 { short[file.firstPiece + file.pieceCount - 1] = rest }
        }
        shortPieces = short
    }

    func isValid(_ piece: Int) -> Bool { piece >= 0 && piece < pieceCount }
    func offset(of piece: Int) -> Int64 { Int64(piece) * pieceLength }
    /// Bytes of a piece that are fetched and stored. The last piece is usually shorter, and in version 2
    /// and hybrid torrents the last one of each file. The piece must be valid.
    func size(of piece: Int) -> Int { shortPieces[piece] ?? fullSize(of: piece) }
    /// With the padding that the version 1 hash covers.
    func fullSize(of piece: Int) -> Int { Int(min(pieceLength, totalLength - offset(of: piece))) }
    func blockCount(of piece: Int) -> Int { (size(of: piece) + Self.blockSize - 1) / Self.blockSize }
    func blockSize(of piece: Int, _ block: Int) -> Int { min(Self.blockSize, size(of: piece) - block * Self.blockSize) }

    /// Whether a request from a peer lies within its piece. All values are untrusted.
    func contains(_ block: BlockRequest) -> Bool {
        isValid(block.piece) && block.offset >= 0 && block.length > 0 && block.length <= size(of: block.piece)
            && block.offset <= size(of: block.piece) - block.length
    }

    /// The same for data that a peer wants from us.
    func containsServable(_ block: BlockRequest) -> Bool {
        guard isValid(block.piece) else { return false }
        let size = servableSize(of: block.piece)
        return block.offset >= 0 && block.length > 0 && block.length <= size && block.offset <= size - block.length
    }

    func servableSize(of piece: Int) -> Int { servesPadding ? fullSize(of: piece) : size(of: piece) }

    /// Whether the padding in a whole piece is anything but zeros.
    func hasFilledPadding(_ data: Data, piece: Int) -> Bool {
        var position = data.startIndex
        for span in spans(offset: offset(of: piece), length: data.count) {
            if files[span.file].isPadding, data[position..<(position + span.length)].contains(where: { $0 != 0 }) { return true }
            position += span.length
        }
        return false
    }

    /// The files under `length` bytes from `offset`, in order. The range must lie in the torrent.
    func spans(offset: Int64, length: Int) -> [Span] {
        precondition(offset >= 0 && length >= 0 && Int64(length) <= totalLength - offset)
        guard length > 0 else { return [] }
        // The last file that starts at or before `offset` and is not empty.
        var low = 0
        var high = files.count
        while high - low > 1 {
            let middle = (low + high) / 2
            if files[middle].offset <= offset { low = middle } else { high = middle }
        }
        var result: [Span] = []
        var position = offset
        let end = offset + Int64(length)
        var index = low
        while position < end {
            let file = files[index]
            let available = file.offset + file.length - position
            if available > 0 {
                let count = min(available, end - position)
                result.append(Span(file: index, fileOffset: position - file.offset, length: Int(count)))
                position += count
            }
            index += 1
        }
        return result
    }

    /// The pieces that hold part of a file. nil for an empty file.
    func pieces(ofFile index: Int) -> ClosedRange<Int>? {
        let file = files[index]
        guard file.length > 0 else { return nil }
        return Int(file.offset / pieceLength)...Int((file.offset + file.length - 1) / pieceLength)
    }
}

struct BlockRequest: Hashable, Sendable {
    var piece: Int
    /// Within the piece.
    var offset: Int
    var length: Int
}
