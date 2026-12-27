import SwiftUI

struct InspectorTrackersTab: View {
    @Bindable var inspector: InspectorModel

    var body: some View {
        VStack(spacing: 0) {
            table
            Divider()
            HStack {
                Spacer()
                Button("Force Re-announce") { inspector.reannounce() }
                    .disabled(!inspector.canReannounce)
                    .help("Ask the trackers for more peers as soon as they allow")
            }
            .padding(8)
        }
        .accessibilityIdentifier("inspector.trackers")
    }

    private var table: some View {
        Table(of: LiveRow<TrackerValue>.self, selection: $inspector.trackerSelection) {
            TableColumn("Tier") { row in cell(row.value.tier.map { $0.formatted() } ?? Format.none) }
                .width(min: 30, ideal: 36)
            TableColumn("Tracker") { row in cell(row.value.host) }
                .width(min: 120, ideal: 180)
            TableColumn("Status") { row in
                Label {
                    Text(row.value.status)
                } icon: {
                    Image(systemName: row.value.symbol)
                        .foregroundStyle(row.value.state == .failed ? Color.orange : .secondary)
                        .accessibilityHidden(true)
                }
            }
            .width(min: 80, ideal: 110)
            TableColumn("Last announce") { row in cell(row.value.lastAnnounce) }.width(min: 60, ideal: 90)
            TableColumn("Next announce") { row in cell(row.value.nextAnnounce) }.width(min: 60, ideal: 90)
            TableColumn("Seeds") { row in cell(number(row.value.seeds)) }.width(min: 40, ideal: 50)
            TableColumn("Leechers") { row in cell(number(row.value.leechers)) }.width(min: 40, ideal: 60)
            TableColumn("Peers") { row in cell(number(row.value.peers)) }.width(min: 40, ideal: 50)
            TableColumn("Last error") { row in cell(row.value.error).help(row.value.error) }.width(min: 80, ideal: 160)
        } rows: {
            ForEach(inspector.trackers.rows) { TableRow($0) }
        }
        .contextMenu(forSelectionType: String.self) { _ in
            Button("Force Re-announce") { inspector.reannounce() }
                .disabled(!inspector.canReannounce)
        }
        .accessibilityLabel("Trackers")
    }

    private func number(_ value: Int?) -> String { value.map { $0.formatted() } ?? Format.none }

    private func cell(_ text: String) -> some View {
        Text(text).lineLimit(1).monospacedDigit()
    }
}
