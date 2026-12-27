import MacDMImport
import SwiftUI

/// HyperDM's downloads and settings, in short. The whole list is behind the disclosure triangle.
struct HyperDMImportSection: View {
    @Bindable var session: ImportSession
    @Binding var isWanted: Bool
    @State private var showsList: Bool

    init(session: ImportSession, isWanted: Binding<Bool>, showsList: Bool = false) {
        self.session = session
        _isWanted = isWanted
        _showsList = State(initialValue: showsList)
    }

    var body: some View {
        Section("Hyper Download Manager") {
            Group { rows }.toggleStyle(.checkbox)
        }
    }

    @ViewBuilder private var rows: some View {
        switch session.phase {
        case .loading:
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text("Reading…")
            }
        case .preview: preview
        case .committing:
            if let current = session.current, let fraction = current.fraction {
                ProgressView(value: fraction) { Text("Copying “\(current.name)”…").lineLimit(1).truncationMode(.middle) }
            } else {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("Importing…")
                }
            }
        case .finished(let report):
            Label {
                Text(ImportWording.totals(report))
                Text(ImportWording.settings(report))
            } icon: {
                Image(systemName: "checkmark.circle")
            }
            DisclosureGroup("Details", isExpanded: $showsList) {
                ForEach(report.jobs, id: \.id) { entry in
                    LabeledContent {
                        Text(ImportWording.result(entry))
                    } label: {
                        Text(verbatim: entry.name).lineLimit(1).truncationMode(.middle)
                        if let reason = entry.reason { Text(verbatim: reason) }
                    }
                }
            }
        case .failed(let message):
            LabeledContent {
                Button("Try Again") { Task { await session.load() } }
            } label: {
                Label { Text(verbatim: message) } icon: { Image(systemName: "exclamationmark.triangle") }
            }
        }
    }

    @ViewBuilder private var preview: some View {
        Toggle(isOn: $isWanted) {
            Text("Import downloads")
            Text(session.subtitle)
        }
        if session.isHyperDMRunning {
            LabeledContent {
                Button("Check Again") { Task { await session.load() } }.disabled(session.isChecking)
            } label: {
                Label("Quit Hyper Download Manager to carry over partial downloads", systemImage: "exclamationmark.triangle")
            }
        }
        Group {
            if session.isRepeat {
                Toggle("Replace my MacDM settings", isOn: $session.replaceSettings)
            } else {
                Toggle("Import settings", isOn: $session.importSettings)
            }
            Toggle("Continue partial downloads where possible", isOn: Binding(
                get: { session.continuePartials && !session.isHyperDMRunning },
                set: { session.continuePartials = $0 }))
                .disabled(session.isHyperDMRunning)
        }
        .disabled(!isWanted)
        DisclosureGroup("Downloads", isExpanded: $showsList) {
            ForEach(session.rows) { row in ImportRowView(row: row, copies: $session.copies) }
        }
        ForEach(Array((session.plan?.warnings ?? []).prefix(4).enumerated()), id: \.offset) { _, warning in
            Text(verbatim: warning).font(.callout).foregroundStyle(.secondary)
        }
    }
}

struct ImportRowView: View {
    let row: ImportRow
    @Binding var copies: Set<UUID>

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: row.symbol)
                .foregroundStyle(row.isSkipped ? .secondary : .primary)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                HStack {
                    Text(verbatim: row.name).lineLimit(1).truncationMode(.middle)
                    Spacer()
                    Text(row.size.map(Format.bytes) ?? Format.none).monospacedDigit().foregroundStyle(.secondary)
                }
                Text(row.title).font(.caption)
                Group {
                    if let reason = row.reason { Text(verbatim: reason) }
                    ForEach(Array(row.warnings.enumerated()), id: \.offset) { _, warning in Text(verbatim: warning) }
                }
                .font(.caption)
                .foregroundStyle(.secondary)
                if let size = row.copySize {
                    Toggle("Copy (needs \(Format.bytes(size)) free)", isOn: Binding(
                        get: { copies.contains(row.id) },
                        set: { if $0 { copies.insert(row.id) } else { copies.remove(row.id) } }))
                        .controlSize(.small)
                }
            }
        }
        .accessibilityElement(children: row.copySize == nil ? .combine : .contain)
    }
}
