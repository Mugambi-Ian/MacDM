import MacDMImport
import MacDMModels
import SwiftUI

/// A saved import report: names and sizes, never links.
struct ImportReportSheet: View {
    let report: ImportReport
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Import Report").font(.headline)
                Text(report.date.formatted(date: .abbreviated, time: .shortened)).foregroundStyle(.secondary)
            }
            Text(ImportWording.totals(report))
            Text(ImportWording.settings(report)).foregroundStyle(.secondary)
            List {
                ForEach(report.jobs, id: \.id) { entry in
                    VStack(alignment: .leading, spacing: 2) {
                        Text(verbatim: entry.name).lineLimit(1).truncationMode(.middle)
                        Text(ImportWording.result(entry)).font(.caption)
                        Group {
                            if let reason = entry.reason { Text(verbatim: reason) }
                            ForEach(Array((entry.warnings ?? []).enumerated()), id: \.offset) { _, warning in
                                Text(verbatim: warning)
                            }
                        }
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    }
                    .accessibilityElement(children: .combine)
                }
                ForEach(Array((report.warnings ?? []).enumerated()), id: \.offset) { _, warning in
                    Label { Text(verbatim: warning) } icon: { Image(systemName: "exclamationmark.triangle") }
                }
            }
            .listStyle(.bordered)
            .frame(height: 260)
            HStack {
                Spacer()
                Button("Done") { dismiss() }
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 520)
    }
}

enum ImportWording {
    static func totals(_ report: ImportReport) -> String {
        var counts: [ImportReport.Result: Int] = [:]
        for entry in report.jobs { counts[entry.result, default: 0] += 1 }
        return String(localized: "Continued: \(counts[.adopted] ?? 0). Imported: \(counts[.imported] ?? 0). Skipped: \(counts[.skipped] ?? 0).")
    }

    static func settings(_ report: ImportReport) -> String {
        switch report.settingsImported {
        case 0: String(localized: "No settings were imported.")
        case 1: String(localized: "1 setting was imported.")
        default: String(localized: "\(report.settingsImported) settings were imported.")
        }
    }

    static func result(_ entry: ImportReport.Entry) -> String {
        switch entry.result {
        case .adopted:
            if let bytes = entry.adoptedBytes {
                String(localized: "Continued, \(Format.bytes(bytes)) already downloaded")
            } else {
                String(localized: "Continued")
            }
        case .imported: String(localized: "Imported")
        case .skipped: String(localized: "Skipped")
        }
    }
}
