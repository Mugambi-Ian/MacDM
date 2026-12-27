import MacDMModels
import SwiftUI

struct InspectorPiecesTab: View {
    let inspector: InspectorModel

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            GeometryReader { geometry in
                let pieces = inspector.job?.torrent?.pieceCount ?? 0
                let layout = PieceMapLayout(pieceCount: pieces, width: geometry.size.width, height: geometry.size.height)
                if let map = inspector.pieceMap(cellLimit: layout.cellLimit) {
                    VStack(alignment: .leading, spacing: 0) {
                        PieceMapView(map: map, layout: layout)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                } else {
                    ContentUnavailableView("No Piece Map", systemImage: "square.grid.3x3",
                                           description: Text("The map is shown while the torrent is downloading and when it is complete."))
                }
            }
            // The text below says the same as the drawing, for the current size of the window.
            if let map = inspector.pieceMap(cellLimit: PieceMapLayout.maximumCells) {
                Text(map.summary).monospacedDigit()
                if map.piecesPerCell > 1 {
                    Text("Large torrents show several pieces in one square.").font(.caption).foregroundStyle(.secondary)
                }
                if map.isApproximate {
                    Text("The positions of missing pieces are approximate.").font(.caption).foregroundStyle(.secondary)
                }
                PieceLegend()
                if let availability = map.availability { AvailabilityBar(availability: availability) }
            }
            if let availability = inspector.numbers?.availability, inspector.job?.status != .completed {
                LabeledContent("Complete copies", value: Format.ratio(availability)).monospacedDigit()
            }
            if !inspector.startedPieces.rows.isEmpty { PiecesUnderWay(pieces: inspector.startedPieces) }
        }
        .padding(12)
        .accessibilityIdentifier("inspector.pieces")
    }
}

/// How a cell of each state looks. Shape and border tell the states apart, not colour alone.
struct PieceStyle {
    var increaseContrast: Bool

    func draw(_ cell: PieceMap.Cell, in rect: CGRect, _ context: inout GraphicsContext) {
        let path = Path(roundedRect: rect, cornerRadius: 1.5)
        switch cell.state {
        case .have:
            context.fill(path, with: .color(.accentColor))
        case .missing:
            context.fill(path, with: .color(.secondary.opacity(0.25)))
        case .partial:
            context.fill(path, with: .color(.secondary.opacity(0.25)))
            var filled = rect
            filled.size.height = rect.height * cell.fraction
            filled.origin.y = rect.maxY - filled.height
            context.fill(Path(filled), with: .color(.accentColor))
        case .unavailable:
            context.stroke(Path(roundedRect: rect.insetBy(dx: 0.75, dy: 0.75), cornerRadius: 1.5),
                           with: .color(increaseContrast ? .primary : .orange), lineWidth: 1.5)
        case .downloading:
            context.fill(path, with: .color(.accentColor.opacity(0.35)))
            context.fill(Path(ellipseIn: rect.insetBy(dx: rect.width * 0.25, dy: rect.height * 0.25)),
                         with: .color(.primary))
        case .unwanted:
            var line = Path()
            line.move(to: CGPoint(x: rect.minX, y: rect.maxY))
            line.addLine(to: CGPoint(x: rect.maxX, y: rect.minY))
            context.stroke(line, with: .color(.secondary.opacity(increaseContrast ? 1 : 0.5)), lineWidth: 1)
        }
        if increaseContrast {
            context.stroke(path, with: .color(.primary), lineWidth: 0.5)
        }
    }
}

struct PieceMapView: View {
    let map: PieceMap
    let layout: PieceMapLayout
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        let rows = (map.cells.count + layout.columns - 1) / max(1, layout.columns)
        // One drawing, however many pieces there are. Nothing in it moves.
        Canvas { context, _ in
            let style = PieceStyle(increaseContrast: contrast == .increased)
            for (index, cell) in map.cells.enumerated() {
                let rect = CGRect(x: Double(index % layout.columns) * layout.side,
                                  y: Double(index / layout.columns) * layout.side,
                                  width: layout.side - 1, height: layout.side - 1)
                style.draw(cell, in: rect, &context)
            }
        }
        .frame(width: Double(layout.columns) * layout.side, height: Double(rows) * layout.side)
        .accessibilityElement()
        .accessibilityLabel("Piece map")
        .accessibilityValue(map.summary)
        .accessibilityAddTraits(.isImage)
    }
}

struct PieceLegend: View {
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        HStack(spacing: 14) {
            entry(PieceMap.Cell(state: .have, fraction: 1), "Downloaded")
            entry(PieceMap.Cell(state: .downloading, fraction: 0), "Downloading")
            entry(PieceMap.Cell(state: .partial, fraction: 0.5), "Partly downloaded")
            entry(PieceMap.Cell(state: .missing, fraction: 0), "Missing")
            entry(PieceMap.Cell(state: .unavailable, fraction: 0), "At no connected peer")
            entry(PieceMap.Cell(state: .unwanted, fraction: 0), "Not wanted")
        }
        .font(.caption)
    }

    private func entry(_ cell: PieceMap.Cell, _ title: LocalizedStringKey) -> some View {
        HStack(spacing: 4) {
            Canvas { context, size in
                PieceStyle(increaseContrast: contrast == .increased)
                    .draw(cell, in: CGRect(origin: .zero, size: size), &context)
            }
            .frame(width: 10, height: 10)
            .accessibilityHidden(true)
            Text(title)
        }
    }
}

/// How many connected peers have each part of the torrent, from its beginning to its end.
struct AvailabilityBar: View {
    let availability: PieceMap.Availability

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Canvas { context, size in
                let most = Double(max(1, availability.parts.max() ?? 1))
                let width = size.width / Double(max(1, availability.parts.count))
                for (index, count) in availability.parts.enumerated() {
                    // The height tells it as well as the shade.
                    let height = size.height * Double(count) / most
                    context.fill(Path(CGRect(x: Double(index) * width, y: size.height - height, width: width, height: height)),
                                 with: .color(.accentColor))
                }
            }
            .frame(height: 18)
            .background(.quaternary, in: .rect(cornerRadius: 2))
            .accessibilityElement()
            .accessibilityLabel("Availability")
            .accessibilityValue(availability.summary)
            .accessibilityAddTraits(.isImage)
            Text(availability.summary).font(.caption).foregroundStyle(.secondary).monospacedDigit().accessibilityHidden(true)
        }
    }
}

struct PiecesUnderWay: View {
    let pieces: LiveRows<TorrentProgress.PieceMap.Started>

    var body: some View {
        Table(of: LiveRow<TorrentProgress.PieceMap.Started>.self) {
            TableColumn("Piece") { row in Text((row.value.piece + 1).formatted()).monospacedDigit() }
                .width(min: 50, ideal: 80)
            TableColumn("Received") { row in
                Text("\(Format.pieceLength(Int64(row.value.received))) of \(Format.pieceLength(Int64(row.value.size)))").monospacedDigit()
            }
        } rows: {
            ForEach(pieces.rows) { TableRow($0) }
        }
        .frame(height: 110)
        .accessibilityLabel("Pieces being downloaded")
    }
}
