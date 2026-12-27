import Foundation
import MacDMModels

/// "Download in order" and "First and last pieces first" (spec/13 section 20.9). The priority of a file
/// comes before either; what they leave open is decided by `base`.
struct OrderedPieces: PieceSelecting {
    let base: any PieceSelecting
    let isInOrder: Bool
    /// The first and the last piece of every wanted file, if these come first.
    let edges: Set<Int>

    /// `base` itself when the owner has chosen nothing.
    static func strategy(_ options: TorrentOptions, _ content: TorrentContent?, base: any PieceSelecting) -> any PieceSelecting {
        guard options.inOrder || options.firstAndLastFirst, let content else { return base }
        var edges: Set<Int> = []
        if options.firstAndLastFirst {
            for (index, file) in zip(content.metainfo.visibleFiles, content.files) where file.wanted {
                guard let pieces = content.geometry.pieces(ofFile: index) else { continue }
                edges.formUnion([pieces.lowerBound, pieces.upperBound])
            }
        }
        return OrderedPieces(base: base, isInOrder: options.inOrder, edges: edges)
    }

    func select(from candidates: [PieceCandidate], verifiedCount: Int) -> Int {
        let highest = candidates.reduce(-1) { max($0, $1.priority) }
        var rest = candidates.filter { $0.priority == highest }
        if !edges.isEmpty {
            let first = rest.filter { edges.contains($0.piece) }
            if let piece = first.map(\.piece).min() { return piece }
        }
        if isInOrder, let piece = rest.map(\.piece).min() { return piece }
        if rest.isEmpty { rest = candidates }
        return base.select(from: rest, verifiedCount: verifiedCount)
    }
}
