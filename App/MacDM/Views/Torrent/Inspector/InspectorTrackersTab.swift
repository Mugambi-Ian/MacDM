import SwiftUI

struct InspectorTrackersTab: View {
    @Bindable var inspector: InspectorModel
    @State private var isAdding = false
    /// The header's menu shows what is hidden at first, for want of room.
    @SceneStorage("inspector.trackers.columns") private var columns = TableColumnCustomization<LiveRow<TrackerValue>>()

    private var chosen: Set<String> { inspector.trackerIDs(inspector.trackerSelection) }

    var body: some View {
        VStack(spacing: 0) {
            table
            Divider()
            if let problem = inspector.trackerProblem, !isAdding {
                Label(problem, systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.red)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding([.horizontal, .top], 8)
            }
            if let reason = inspector.trackerReason {
                Text(reason)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .textSelection(.enabled)
                    .padding([.horizontal, .top], 8)
            }
            buttons.padding(8)
        }
        .sheet(isPresented: $isAdding) { AddTrackersSheet(inspector: inspector) }
        // Asked for on this tab, so they are gone when it is left.
        .onDisappear { inspector.hideAddresses() }
        .accessibilityIdentifier("inspector.trackers")
    }

    private var buttons: some View {
        HStack {
            Button("Add…") {
                inspector.trackerProblem = nil
                isAdding = true
            }
            .disabled(!inspector.canEditTrackers)
            .accessibilityLabel("Add Trackers")
            Button("Remove") { remove(chosen) }
                .disabled(!inspector.canEditTrackers || chosen.isEmpty)
                .accessibilityLabel("Remove Trackers")
            ControlGroup {
                Button { move(up: true) } label: { Label("Move Up", systemImage: "chevron.up") }
                    .disabled(!inspector.canMoveTracker(up: true))
                    .help("Ask this tracker earlier")
                Button { move(up: false) } label: { Label("Move Down", systemImage: "chevron.down") }
                    .disabled(!inspector.canMoveTracker(up: false))
                    .help("Ask this tracker later")
            }
            .labelStyle(.iconOnly)
            .fixedSize()
            showButton(chosen)
            if inspector.job?.torrent?.isPrivate == true {
                Text("The trackers of a private torrent can’t be changed.").font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            Button("Force Re-announce") { inspector.reannounce() }
                .disabled(!inspector.canReannounce)
                .help("Ask the trackers for more peers as soon as they allow")
        }
    }

    private func showButton(_ ids: Set<String>) -> some View {
        Button(inspector.addressesAreShown(ids) ? "Hide Address" : "Show Address") {
            Task { await inspector.toggleAddresses(ids) }
        }
        .disabled(ids.isEmpty)
        .help("The full address can contain a key that identifies you to the tracker")
    }

    private func remove(_ ids: Set<String>) {
        guard inspector.canEditTrackers, !ids.isEmpty else { return }
        Task { await inspector.removeTrackers(ids) }
    }

    private func move(up: Bool) {
        guard inspector.canMoveTracker(up: up), let id = inspector.trackerSelection.first else { return }
        Task { await inspector.moveTracker(id, up: up) }
    }

    private var table: some View {
        Table(of: LiveRow<TrackerValue>.self, selection: $inspector.trackerSelection, columnCustomization: $columns) {
            TableColumn("Tier") { row in cell(row.value.tier.map { $0.formatted() } ?? Format.none) }
                .width(min: 26, ideal: 28, max: 50)
                .customizationID("tier")
            TableColumn("Tracker") { row in TrackerAddressCell(inspector: inspector, row: row) }
                .width(min: 100, ideal: 168, max: 500)
                .customizationID("tracker")
            TableColumn("Status") { row in
                Label {
                    Text(row.value.status)
                } icon: {
                    Image(systemName: row.value.symbol)
                        .foregroundStyle(row.value.state == .failed ? Color.orange : .secondary)
                        .accessibilityHidden(true)
                }
            }
            .width(min: 80, ideal: 134, max: 160)
            .customizationID("status")
            // Next to the status, so that the reason is in sight without scrolling.
            TableColumn("Last Error") { row in cell(row.value.error).help(row.value.error) }
                .width(min: 80, ideal: 104, max: .infinity)
                .customizationID("error")
            TableColumn("Announced") { row in cell(row.value.lastAnnounce) }
                .width(min: 60, ideal: 68, max: 90)
                .customizationID("last")
            TableColumn("Next") { row in cell(row.value.nextAnnounce) }
                .width(min: 44, ideal: 46, max: 90)
                .customizationID("next")
            TableColumn("Seeds") { row in cell(number(row.value.seeds)) }.width(min: 36, ideal: 40, max: 70)
                .customizationID("seeds")
            TableColumn("Leechers") { row in cell(number(row.value.leechers)) }.width(min: 40, ideal: 60, max: 90)
                .customizationID("leechers")
                .defaultVisibility(.hidden)
            TableColumn("Completed") { row in cell(number(row.value.completed)) }.width(min: 40, ideal: 70, max: 90)
                .customizationID("completed")
                .defaultVisibility(.hidden)
            TableColumn("Peers") { row in cell(number(row.value.peers)) }
                .width(min: 36, ideal: 40, max: 70)
                .customizationID("peers")
        } rows: {
            ForEach(inspector.trackers.rows) { TableRow($0) }
        }
        .contextMenu(forSelectionType: String.self) { ids in
            let ids = inspector.trackerIDs(ids)
            showButton(ids)
            Button("Copy Address") { Task { await inspector.copyAddresses(ids) } }
                .disabled(ids.isEmpty)
            Divider()
            Button("Remove") { remove(ids) }
                .disabled(!inspector.canEditTrackers || ids.isEmpty)
            Divider()
            Button("Force Re-announce") { inspector.reannounce() }
                .disabled(!inspector.canReannounce)
        }
        .onCopyCommand {
            let ids = chosen
            Task { await inspector.copyAddresses(ids) }
            return []
        }
        .onDeleteCommand { remove(chosen) }
        .accessibilityLabel("Trackers")
    }

    private func number(_ value: Int?) -> String { value.map { $0.formatted() } ?? Format.none }

    private func cell(_ text: String) -> some View {
        Text(text).lineLimit(1).monospacedDigit()
    }
}

/// The host, or the whole address once the owner has asked for it.
private struct TrackerAddressCell: View {
    let inspector: InspectorModel
    let row: LiveRow<TrackerValue>

    var body: some View {
        Text(inspector.shownAddresses[row.id] ?? row.value.host)
            .lineLimit(1)
            .truncationMode(.middle)
            .textSelection(.enabled)
    }
}

struct AddTrackersSheet: View {
    let inspector: InspectorModel
    @Environment(\.dismiss) private var dismiss
    @State private var text = ""
    @State private var isWorking = false
    @FocusState private var isFocused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Add Trackers").font(.headline)
            Text("One address on each line. Trackers on neighboring lines share a tier; an empty line starts the next one.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            TextEditor(text: $text)
                .font(.body.monospaced())
                .focused($isFocused)
                .frame(minHeight: 120)
                .border(.separator)
                .accessibilityLabel("Tracker addresses")
            if let problem = inspector.trackerProblem {
                Label(problem, systemImage: "exclamationmark.triangle").foregroundStyle(.red)
            }
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("Add") { add() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(isWorking || text.allSatisfy(\.isWhitespace))
            }
        }
        .padding(20)
        .frame(width: 480)
        .onAppear { isFocused = true }
        .onDisappear { inspector.trackerProblem = nil }
    }

    private func add() {
        isWorking = true
        Task {
            let added = await inspector.addTrackers(text)
            isWorking = false
            if added {
                dismiss()
            } else if let problem = inspector.trackerProblem {
                AccessibilityNotification.Announcement(problem).post()
            }
        }
    }
}
