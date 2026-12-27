import MacDMImport
import SwiftUI

/// Importing from browsers, as sections of a grouped `Form`: in its own sheet and in the welcome window.
struct BrowserImportSections: View {
    @Bindable var session: BrowserImportSession
    /// Days after which completed downloads leave the list; 0: never.
    var removesCompletedAfterDays = 0

    var body: some View {
        switch session.phase {
        case .idle, .scanning, .importing: progress
        case .ready: choices
        case .finished(let summary): BrowserImportResult(summary: summary)
        case .failed(let message): failed(message)
        }
    }

    private var progress: some View {
        Section("Browsers") {
            if let fraction = session.progressFraction {
                ProgressView(value: fraction) { text }
            } else {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    text
                }
            }
        }
    }

    private var text: some View { Text(session.progressText).lineLimit(1).truncationMode(.middle) }

    private func failed(_ message: String) -> some View {
        Section("Browsers") {
            LabeledContent {
                Button("Try Again") { Task { await session.load() } }
            } label: {
                Label(message, systemImage: "exclamationmark.triangle")
            }
        }
    }

    // MARK: Choices

    @ViewBuilder private var choices: some View {
        if session.rows.isEmpty {
            Section("Browsers") {
                Text("No Chrome, Chromium, Brave, Edge, Arc, or Vivaldi data was found on this Mac.")
                    .foregroundStyle(.secondary)
            }
        } else {
            Section {
                ForEach(session.rows) { row in profile(row) }
            } header: {
                HStack {
                    Text("Browser Profiles")
                    Spacer()
                    Button("Check Again") { Task { await session.load() } }
                        .controlSize(.small)
                        .font(.body)
                }
            }
            if session.rows.contains(where: \.canImport) { kinds.toggleStyle(.checkbox) }
            leftOut
        }
    }

    @ViewBuilder private func profile(_ row: BrowserImportRow) -> some View {
        if row.canImport {
            Toggle(isOn: Binding(get: { session.selected.contains(row.id) },
                                 set: { if $0 { session.selected.insert(row.id) } else { session.selected.remove(row.id) } })) {
                Text(verbatim: row.title)
                Text(verbatim: row.detail)
            }
            .toggleStyle(.checkbox)
        } else {
            Label {
                Text(verbatim: row.title)
                Text(verbatim: row.detail)
            } icon: {
                Image(systemName: row.isProblem ? "exclamationmark.triangle" : "minus").foregroundStyle(.secondary)
            }
            .accessibilityElement(children: .combine)
        }
    }

    private var kinds: some View {
        Section {
            ForEach(BrowserDownloadKind.allCases, id: \.self) { kind in
                let count = session.count(kind)
                if count > 0 {
                    Toggle(isOn: Binding(get: { session.kinds.contains(kind) },
                                         set: { if $0 { session.kinds.insert(kind) } else { session.kinds.remove(kind) } })) {
                        Text("\(BrowserImportWording.title(kind)) (\(count.formatted()))")
                        Text(BrowserImportWording.detail(kind))
                    }
                }
            }
            if session.continuable > 0 {
                Toggle(isOn: $session.continuesPartialFiles) {
                    Text("Continue partial files where possible (\(session.continuable.formatted()))")
                    Text("MacDM copies the partial file. The rest start from the beginning.")
                }
            }
        } header: {
            Text("What to Import")
        } footer: {
            if removesCompletedAfterDays > 0, session.kinds.contains(.finished) || session.kinds.contains(.missingFile) {
                Text("Settings > General removes completed downloads from the list after \(removesCompletedAfterDays) days, so older ones will not stay. Their files do.")
            }
        }
    }

    @ViewBuilder private var leftOut: some View {
        if !session.leftOut.isEmpty {
            Section("Will Be Left Out") { LeftOutRows(counts: session.leftOut) }
        }
    }
}

private struct LeftOutRows: View {
    let counts: [BrowserLeftOutReason: Int]

    var body: some View {
        ForEach(BrowserLeftOutReason.allCases.filter { counts[$0] ?? 0 > 0 }, id: \.self) { reason in
            LabeledContent(BrowserImportWording.reason(reason)) { Text((counts[reason] ?? 0).formatted()).monospacedDigit() }
        }
    }
}

/// What was imported, what was not, and why.
struct BrowserImportResult: View {
    let summary: BrowserImportSummary

    var body: some View {
        Section("Browsers") {
            Label(BrowserImportWording.total(summary), systemImage: summary.total == 0 ? "info.circle" : "checkmark.circle")
                .accessibilityIdentifier("browserImport.total")
            ForEach(BrowserDownloadKind.allCases.filter { summary.imported[$0] ?? 0 > 0 }, id: \.self) { kind in
                LabeledContent(BrowserImportWording.title(kind)) { number(summary.imported[kind] ?? 0) }
            }
            if summary.continued > 0 { LabeledContent(BrowserImportWording.continued(summary)) { number(summary.continued) } }
        }
        if !summary.notContinued.isEmpty {
            Section("Will Start from the Beginning") {
                ForEach(summary.notContinued.sorted { ($1.value, $0.key) < ($0.value, $1.key) }, id: \.key) { reason, count in
                    LabeledContent { number(count) } label: { Text(verbatim: reason) }
                }
            }
        }
        if !summary.leftOut.isEmpty {
            Section("Left Out") { LeftOutRows(counts: summary.leftOut) }
        }
        if !summary.failures.isEmpty {
            Section("Could Not Be Read") {
                ForEach(summary.failures, id: \.profile.id) { failure in
                    VStack(alignment: .leading) {
                        Text(verbatim: BrowserImportWording.title(failure.profile))
                        Text(verbatim: failure.problem.message).font(.callout).foregroundStyle(.secondary)
                    }
                }
            }
        }
    }

    private func number(_ count: Int) -> some View { Text(count.formatted()).monospacedDigit() }
}

/// File > Import from Browser….
struct BrowserImportSheet: View {
    let model: AppModel
    @Bindable var session: BrowserImportSession
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Import from Browser").font(.headline)
                Text("MacDM reads the browsers’ download lists. It changes nothing in them, and nothing leaves this Mac.")
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding([.horizontal, .top], 20)
            .padding(.bottom, 6)
            Form { BrowserImportSections(session: session, removesCompletedAfterDays: model.settings.removeCompletedAfterDays) }
                .formStyle(.grouped)
                .frame(height: 400)
            Divider()
            HStack {
                Spacer()
                buttons
            }
            .padding(20)
        }
        .frame(width: 560)
        .interactiveDismissDisabled(session.phase == .importing)
        .task { if session.phase == .idle { await session.load() } }
        .onDisappear { session.cancel() }
    }

    @ViewBuilder private var buttons: some View {
        switch session.phase {
        case .finished:
            Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
        case .importing:
            Button("Stop", role: .cancel) { session.cancel() }.keyboardShortcut(.cancelAction)
        default:
            Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
            Button("Import") { Task { await session.startImport() } }
                .keyboardShortcut(.defaultAction)
                .disabled(!session.canImport)
        }
    }
}
