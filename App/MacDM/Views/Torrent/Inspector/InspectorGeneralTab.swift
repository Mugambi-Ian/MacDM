import MacDMModels
import SwiftUI

struct InspectorGeneralTab: View {
    let inspector: InspectorModel

    var body: some View {
        if let row = inspector.row {
            Form {
                header(row)
                ForEach(inspector.generalSections) { section in
                    Section(section.title) {
                        ForEach(section.lines) { line in
                            LabeledContent(line.label) {
                                HStack {
                                    Text(line.value)
                                        .textSelection(.enabled)
                                        .monospacedDigit()
                                        .multilineTextAlignment(.trailing)
                                        .lineLimit(8)
                                    if line.id == .infoHash || line.id == .infoHashV2 {
                                        Button("Copy") { inspector.copyHash(line.id) }
                                            .accessibilityLabel("Copy \(line.label)")
                                    }
                                }
                            }
                        }
                    }
                }
                if !inspector.webSeeds.isEmpty {
                    Section("Web Seeds") {
                        ForEach(inspector.webSeeds) { WebSeedLine(seed: $0) }
                    }
                }
                Section("Seeding") {
                    SeedingPicker(title: "Seeding", choice: Binding(
                        get: { SeedingChoice(row.job.torrent?.seedPolicy) },
                        set: { inspector.app.update(row.id, .seedPolicy($0.policy)) }))
                }
            }
            .formStyle(.grouped)
            .accessibilityIdentifier("inspector.general")
        }
    }

    private func header(_ row: JobRow) -> some View {
        Section {
            LabeledContent("Name") {
                Text(row.job.name).textSelection(.enabled).lineLimit(3)
            }
            if let location = inspector.saveLocation {
                LabeledContent("Save location") {
                    HStack {
                        Text(location).lineLimit(2).truncationMode(.middle).textSelection(.enabled).help(location)
                        Button("Reveal") { inspector.revealLocation() }
                            .accessibilityLabel("Reveal in Finder")
                    }
                }
            }
            if let fraction = row.fraction {
                LabeledContent("Progress") {
                    HStack {
                        ProgressView(value: fraction)
                            .accessibilityLabel("Progress")
                            .accessibilityValue(Format.percent(fraction))
                        Text(Format.percent(fraction)).monospacedDigit().accessibilityHidden(true)
                    }
                }
            }
            if let error = row.job.lastError {
                Label(error.message, systemImage: "exclamationmark.triangle").foregroundStyle(.red)
            }
            ForEach(Array(row.job.warnings.enumerated()), id: \.offset) { _, warning in
                Label(warning, systemImage: "exclamationmark.circle").foregroundStyle(.secondary)
            }
        }
    }
}

private struct WebSeedLine: View {
    let seed: WebSeedValue

    var body: some View {
        LabeledContent(seed.host) {
            VStack(alignment: .trailing, spacing: 2) {
                Label(seed.status, systemImage: seed.symbol).monospacedDigit()
                if let detail = seed.detail { Text(detail).font(.caption).foregroundStyle(.secondary) }
            }
        }
        .accessibilityElement(children: .combine)
    }
}
