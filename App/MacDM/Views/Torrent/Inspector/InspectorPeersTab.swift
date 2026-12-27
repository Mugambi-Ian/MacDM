import MacDMModels
import SwiftUI

/// Only tells the table which header is sorted; the model does the sorting.
struct PeerHeaderSort: SortComparator {
    var column: PeerColumn
    var order: SortOrder = .forward

    func compare(_ lhs: LiveRow<PeerValue>, _ rhs: LiveRow<PeerValue>) -> ComparisonResult {
        MainActor.assumeIsolated { column.compare(lhs.value, rhs.value) }
    }
}

struct InspectorPeersTab: View {
    @Bindable var inspector: InspectorModel
    @State private var showLegend = false

    private var sortOrder: Binding<[PeerHeaderSort]> {
        Binding {
            [PeerHeaderSort(column: inspector.peerSort.column,
                            order: inspector.peerSort.ascending ? .forward : .reverse)]
        } set: { new in
            guard let first = new.first else { return }
            inspector.peerSort = PeerSort(column: first.column, ascending: first.order == .forward)
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            table
                .overlay {
                    if inspector.peers.rows.isEmpty {
                        ContentUnavailableView("No Peers Connected", systemImage: "person.2")
                    }
                }
            Divider()
            HStack {
                Text("\(inspector.peers.rows.count) connected").monospacedDigit().foregroundStyle(.secondary)
                Spacer()
                Button("Flag Legend") { showLegend = true }
                    .popover(isPresented: $showLegend, arrowEdge: .top) { PeerFlagLegend() }
            }
            .padding(8)
        }
        .onChange(of: inspector.peerSort) {
            AccessibilityNotification.Announcement(inspector.peerSort.announcement).post()
        }
        .accessibilityIdentifier("inspector.peers")
    }

    private var table: some View {
        Table(of: LiveRow<PeerValue>.self, selection: $inspector.peerSelection, sortOrder: sortOrder) {
            column(.address) { $0.address }.width(min: 110, ideal: 150)
            column(.client) { $0.client }.width(min: 80, ideal: 130)
            TableColumn(PeerColumn.flags.title, sortUsing: PeerHeaderSort(column: .flags)) { row in
                Text(PeerFlags.letters(row.value.flags))
                    .monospaced()
                    .help(PeerFlags.spoken(row.value.flags))
                    .accessibilityLabel(PeerFlags.spoken(row.value.flags))
            }
            .width(min: 40, ideal: 60)
            column(.progress) { Format.percent($0.progress) }.width(min: 50, ideal: 60)
            column(.download) { Format.speed($0.downloadBytesPerSecond) }.width(min: 60, ideal: 80)
            column(.upload) { Format.speed($0.uploadBytesPerSecond) }.width(min: 60, ideal: 80)
            column(.encrypted) { $0.isEncrypted ? String(localized: "Yes") : String(localized: "No") }
                .width(min: 50, ideal: 70)
            column(.connection, PeerColumn.connectionText).width(min: 60, ideal: 100)
            column(.source, PeerColumn.sourceText).width(min: 60, ideal: 110)
        } rows: {
            ForEach(inspector.peers.rows) { TableRow($0) }
        }
        .alternatingRowBackgrounds(inspector.peers.rows.isEmpty ? .disabled : .enabled)
        .contextMenu(forSelectionType: String.self) { ids in
            Button("Copy Address") { inspector.copyPeerAddresses(ids) }
                .disabled(ids.isEmpty)
        }
        .onCopyCommand {
            inspector.copyPeerAddresses(inspector.peerSelection)
            return []
        }
        .accessibilityLabel("Peers")
    }

    private func column(_ column: PeerColumn, _ text: @escaping (PeerValue) -> String)
        -> TableColumn<LiveRow<PeerValue>, PeerHeaderSort, PeerCell, Text> {
        TableColumn(column.title, sortUsing: PeerHeaderSort(column: column)) { row in
            PeerCell(row: row, text: text)
        }
    }
}

struct PeerCell: View {
    let row: LiveRow<PeerValue>
    let text: (PeerValue) -> String

    var body: some View {
        Text(text(row.value)).lineLimit(1).truncationMode(.middle).monospacedDigit()
    }
}

struct PeerFlagLegend: View {
    var body: some View {
        Grid(alignment: .leading, horizontalSpacing: 10, verticalSpacing: 4) {
            ForEach(PeerFlags.order, id: \.self) { flag in
                GridRow {
                    Text(PeerFlags.letter(flag)).monospaced().bold()
                    Text(PeerFlags.meaning(flag))
                }
                .accessibilityElement(children: .combine)
            }
        }
        .fixedSize()
        .padding(14)
    }
}
