import MacDMImport
import SwiftUI

/// "Import from Hyper Download Manager" (spec/05 section 9).
struct ImportSheet: View {
    let model: AppModel
    @Bindable var session: ImportSession
    @State private var showingReport = false
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Import from Hyper Download Manager").font(.headline)
                if !session.subtitle.isEmpty {
                    Text(session.subtitle).foregroundStyle(.secondary)
                }
            }
            switch session.phase {
            case .loading: loading
            case .preview: preview
            case .committing: committing
            case .finished(let report): finished(report)
            case .failed(let message): failed(message)
            }
        }
        .padding(20)
        .frame(width: 560)
        .interactiveDismissDisabled(session.phase == .committing)
        .task { await session.load() }
        .sheet(isPresented: $showingReport) {
            if case .finished(let report) = session.phase { ImportReportSheet(report: report) }
        }
    }

    private var loading: some View {
        VStack(alignment: .trailing) {
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text("Reading…")
                Spacer()
            }
            Button("Not Now", role: .cancel) { dismiss() }
                .keyboardShortcut(.cancelAction)
        }
    }

    // MARK: Preview

    @ViewBuilder private var preview: some View {
        if session.isHyperDMRunning {
            HStack {
                Label("Quit Hyper Download Manager to carry over partial downloads",
                      systemImage: "exclamationmark.triangle")
                Spacer()
                Button("Check Again") { Task { await session.load() } }
                    .disabled(session.isChecking)
            }
            .accessibilityIdentifier("import.running")
        }
        List(session.rows) { row in
            ImportRowView(row: row, copies: $session.copies)
        }
        .listStyle(.bordered)
        .frame(height: 260)
        .accessibilityIdentifier("import.list")
        ForEach(Array((session.plan?.warnings ?? []).prefix(4).enumerated()), id: \.offset) { _, warning in
            Text(verbatim: warning).font(.caption).foregroundStyle(.secondary)
        }
        if session.isRepeat {
            Toggle("Replace my MacDM settings", isOn: $session.replaceSettings)
        } else {
            Toggle("Import settings", isOn: $session.importSettings)
        }
        Toggle("Continue partial downloads where possible", isOn: Binding(
            get: { session.continuePartials && !session.isHyperDMRunning },
            set: { session.continuePartials = $0 }))
            .disabled(session.isHyperDMRunning)
        Text("MacDM does not change Hyper Download Manager’s files. Imported downloads arrive paused.")
            .font(.caption)
            .foregroundStyle(.secondary)
        HStack {
            Button("Don’t Ask Again") {
                model.stopOfferingImport()
                dismiss()
            }
            Spacer()
            Button("Not Now", role: .cancel) { dismiss() }
                .keyboardShortcut(.cancelAction)
            Button("Import") { Task { await session.commit() } }
                .keyboardShortcut(.defaultAction)
                .disabled(!session.canImport)
        }
    }

    // MARK: Commit and result

    private var committing: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let current = session.current {
                if let fraction = current.fraction {
                    ProgressView(value: fraction) { Text("Copying “\(current.name)”…") }
                } else {
                    ProgressView { Text("Preparing “\(current.name)”…") }
                }
            } else {
                ProgressView { Text("Importing…") }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func finished(_ report: ImportReport) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Label(ImportWording.totals(report), systemImage: "checkmark.circle")
                .accessibilityIdentifier("import.totals")
            Text(ImportWording.settings(report)).foregroundStyle(.secondary)
            HStack {
                Button("Show Report") { showingReport = true }
                Spacer()
                Button("Done") { dismiss() }
                    .keyboardShortcut(.defaultAction)
            }
        }
    }

    private func failed(_ message: String) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Label(message, systemImage: "exclamationmark.triangle")
            HStack {
                Spacer()
                Button("Close", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("Try Again") { Task { await session.load() } }
                    .keyboardShortcut(.defaultAction)
            }
        }
    }
}

private struct ImportRowView: View {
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
