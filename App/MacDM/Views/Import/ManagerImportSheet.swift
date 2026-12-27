import MacDMImport
import SwiftUI

/// Importing from download managers and torrent apps, as sections of a grouped `Form`: in its own sheet
/// and in the welcome window.
struct ManagerImportSections: View {
    @Bindable var session: ManagerImportSession
    /// Days after which completed downloads leave the list; 0: never.
    var removesCompletedAfterDays = 0
    /// Nothing else is offered next to it: then it says so when nothing is found, and HyperDM's list is open.
    var isAlone = true

    var body: some View {
        if session.isEmpty {
            if isAlone {
                Section {
                    Text("No download manager or torrent app that MacDM can import from was found on this Mac.")
                } footer: {
                    Text("MacDM looks for \(OtherAppWording.known).")
                }
            }
        } else {
            OtherAppSections(session: session.apps, removesCompletedAfterDays: removesCompletedAfterDays)
            if let hyperDM = session.hyperDM {
                HyperDMImportSection(session: hyperDM, isWanted: $session.importsHyperDM, showsList: isAlone)
            }
        }
    }
}

private struct OtherAppSections: View {
    @Bindable var session: OtherAppImportSession
    var removesCompletedAfterDays: Int

    var body: some View {
        switch session.phase {
        case .idle, .scanning, .importing: progress
        case .ready: if !session.rows.isEmpty { choices }
        case .finished(let summary): OtherAppResult(summary: summary)
        case .failed(let message):
            Section("Other Apps") {
                LabeledContent {
                    Button("Try Again") { Task { await session.load() } }
                } label: {
                    Label(message, systemImage: "exclamationmark.triangle")
                }
            }
        }
    }

    private var progress: some View {
        Section("Other Apps") {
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

    @ViewBuilder private var choices: some View {
        Section {
            ForEach(session.rows) { row in app(row) }
        } header: {
            HStack {
                Text("Other Apps")
                Spacer()
                Button("Check Again") { Task { await session.load() } }
                    .controlSize(.small)
                    .font(.body)
            }
        } footer: {
            VStack(alignment: .leading, spacing: 4) {
                if session.count(.finishedTorrent) + session.count(.unfinishedTorrent) > 0 { TorrentAdvice() }
                if removesCompletedAfterDays > 0, session.count(.finished) + session.count(.finishedTorrent) > 0 {
                    Text("Settings > General removes completed downloads from the list after \(removesCompletedAfterDays) days, so older ones will not stay. Their files do.")
                }
            }
        }
        if !session.leftOut.isEmpty {
            Section("Will Be Left Out") { OtherAppLeftOutRows(counts: session.leftOut) }
        }
    }

    @ViewBuilder private func app(_ row: OtherAppRow) -> some View {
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
}

/// Two apps must not write the same files.
private struct TorrentAdvice: View {
    var body: some View {
        Text("Before you start an imported torrent in MacDM, stop it in the other app, or remove it there but keep its files.")
    }
}

private struct OtherAppLeftOutRows: View {
    let counts: [OtherAppLeftOutReason: Int]

    var body: some View {
        ForEach(OtherAppLeftOutReason.allCases.filter { counts[$0] ?? 0 > 0 }, id: \.self) { reason in
            LabeledContent(OtherAppWording.reason(reason)) { Text((counts[reason] ?? 0).formatted()).monospacedDigit() }
        }
    }
}

/// What was imported, what was not, and why.
private struct OtherAppResult: View {
    let summary: OtherAppImportSummary

    var body: some View {
        Section {
            Label(OtherAppWording.total(summary), systemImage: summary.total == 0 ? "info.circle" : "checkmark.circle")
                .accessibilityIdentifier("otherApps.total")
            ForEach(OtherAppDownloadKind.allCases.filter { summary.imported[$0] ?? 0 > 0 }, id: \.self) { kind in
                LabeledContent(OtherAppWording.title(kind)) { number(summary.imported[kind] ?? 0) }
            }
            if summary.continued > 0 {
                LabeledContent {
                    number(summary.continued)
                } label: {
                    Text("Unfinished torrents with their data")
                    Text("It is checked when you start them.")
                }
            }
        } header: {
            Text("Other Apps")
        } footer: {
            if summary.imported[.finishedTorrent] ?? 0 > 0 || summary.imported[.unfinishedTorrent] ?? 0 > 0 { TorrentAdvice() }
        }
        if !summary.notContinued.isEmpty {
            Section("Will Start from the Beginning") {
                ForEach(summary.notContinued.sorted { ($1.value, $0.key) < ($0.value, $1.key) }, id: \.key) { reason, count in
                    LabeledContent { number(count) } label: { Text(verbatim: reason) }
                }
            }
        }
        if !summary.leftOut.isEmpty {
            Section("Left Out") { OtherAppLeftOutRows(counts: summary.leftOut) }
        }
        if !summary.failures.isEmpty {
            Section("Could Not Be Read") {
                ForEach(OtherApp.allCases.filter { summary.failures[$0] != nil }) { app in
                    VStack(alignment: .leading) {
                        Text(verbatim: app.name)
                        Text(verbatim: summary.failures[app]?.message ?? "").font(.callout).foregroundStyle(.secondary)
                    }
                }
            }
        }
    }

    private func number(_ count: Int) -> some View { Text(count.formatted()).monospacedDigit() }
}

/// File > Import from Download Manager… (spec/05 section 9).
struct ManagerImportSheet: View {
    let model: AppModel
    @Bindable var session: ManagerImportSession
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Import from Download Manager").font(.headline)
                Text("MacDM reads the lists of other apps and changes nothing in them. Files stay where they are, and unfinished downloads arrive paused.")
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding([.horizontal, .top], 20)
            .padding(.bottom, 6)
            Form { ManagerImportSections(session: session, removesCompletedAfterDays: model.settings.removeCompletedAfterDays) }
                .formStyle(.grouped)
                .frame(height: 440)
            Divider()
            HStack {
                Spacer()
                buttons
            }
            .padding(20)
        }
        .frame(width: 560)
        .interactiveDismissDisabled(session.isImporting)
        .task { await session.load() }
        .onDisappear { session.close() }
    }

    @ViewBuilder private var buttons: some View {
        if session.canStop {
            Button("Stop", role: .cancel) { session.apps.cancel() }.keyboardShortcut(.cancelAction)
        } else if session.isImporting {
            Button("Import") {}.disabled(true)
        } else if session.isFinished, !session.canImport {
            Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
        } else {
            Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
            Button("Import") { Task { await session.startImport() } }
                .keyboardShortcut(.defaultAction)
                .disabled(!session.canImport)
        }
    }
}
