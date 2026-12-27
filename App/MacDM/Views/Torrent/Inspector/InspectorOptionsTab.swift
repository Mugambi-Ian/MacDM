import MacDMModels
import SwiftUI

/// Limits, order, seeding and files of one torrent.
struct InspectorOptionsTab: View {
    let inspector: InspectorModel

    var body: some View {
        if let row = inspector.row, let options = row.job.torrent?.options {
            Form {
                TorrentFilesStatus(model: inspector.app, row: row)
                limits(row, options)
                Section("Order") {
                    toggle("Download in order", \.inOrder, row, options)
                    toggle("First and last pieces first", \.firstAndLastFirst, row, options)
                    note("Both help to play a file before it is complete. The torrent may take longer.")
                }
                seeding(row, options)
                files(row)
            }
            .formStyle(.grouped)
            // The fields belong to one torrent.
            .id(row.id)
            .accessibilityIdentifier("inspector.options")
        }
    }

    private func limits(_ row: JobRow, _ options: TorrentOptions) -> some View {
        let id = row.id
        return Section("Limits") {
            SpeedLimitField(title: "Download limit", limit: row.job.speedLimit) { inspector.app.update(id, .speedLimit($0)) }
            SpeedLimitField(title: "Upload limit", limit: options.uploadLimit) { new in change(id) { $0.uploadLimit = new } }
            toggle("Ignore the limits for all downloads", \.ignoresGlobalLimits, row, options)
            NumberField(title: "Peers", value: Binding(
                get: { options.maximumPeers ?? 0 }, set: { new in change(id) { $0.maximumPeers = new == 0 ? nil : new } }),
                range: 0...SettingsRange.torrentPeers.upperBound, step: 5, zero: String(localized: "Default"))
            NumberField(title: "Upload slots", value: Binding(
                get: { options.uploadSlots ?? 0 }, set: { new in change(id) { $0.uploadSlots = new == 0 ? nil : new } }),
                range: 0...SettingsRange.torrentUploadSlots.upperBound, zero: String(localized: "Default"))
        }
    }

    private func seeding(_ row: JobRow, _ options: TorrentOptions) -> some View {
        Section("Seeding") {
            Toggle(isOn: Binding(get: { options.isForced }, set: { inspector.app.forceStart([row.id], $0) })) {
                Text("Force Start")
                Text("Runs whatever the queue limits say. Pausing it, or stopping to seed, turns this off.")
            }
            SeedingPicker(title: "Seeding", choice: Binding(
                get: { SeedingChoice(row.job.torrent?.seedPolicy) },
                set: { inspector.app.update(row.id, .seedPolicy($0.policy)) }))
            if JobAction.superSeeding.isEnabled(for: [ActionItem(row.job)]) {
                toggle("Super-seeding", \.superSeeding, row, options,
                       note: "Shows each piece to one peer at a time, so that a new torrent spreads with little upload.")
            }
        }
    }

    private func files(_ row: JobRow) -> some View {
        let items = [ActionItem(row.job)]
        func button(_ title: LocalizedStringKey, _ action: JobAction) -> some View {
            Button(title) { inspector.app.perform(action, on: [row.id]) }
                .disabled(!action.isEnabled(for: items) || row.isWorkingOnFiles)
        }
        return Section("Files") {
            LabeledContent("Location") { FolderLabel(path: row.job.folder) }
            HStack {
                button("Set Location…", .setLocation)
                button("Rename…", .rename)
                button("Check Files", .recheck)
            }
        }
    }

    private func change(_ id: Job.ID, _ edit: @escaping @Sendable (inout TorrentOptions) -> Void) {
        inspector.app.changeOptions([id], edit)
    }

    private func toggle(_ title: LocalizedStringKey, _ value: WritableKeyPath<TorrentOptions, Bool> & Sendable,
                        _ row: JobRow, _ options: TorrentOptions, note: LocalizedStringKey? = nil) -> some View {
        Toggle(isOn: Binding(get: { options[keyPath: value] },
                             set: { new in change(row.id) { $0[keyPath: value] = new } })) {
            Text(title)
            if let note { Text(note) }
        }
    }

    private func note(_ text: LocalizedStringKey) -> some View {
        Text(text).font(.caption).foregroundStyle(.secondary)
    }
}

/// What is wrong with the files of a torrent, with ways out, or what is being done to them.
struct TorrentFilesStatus: View {
    let model: AppModel
    let row: JobRow

    var body: some View {
        if let work = row.fileWork {
            Section {
                HStack {
                    ProgressView(value: work.fraction) { Text(work.title) }
                        .accessibilityValue(Format.percent(work.fraction))
                    Text(Format.percent(work.fraction)).monospacedDigit().accessibilityHidden(true)
                    Button("Cancel") { model.perform(.stopFileWork, on: [row.id]) }
                }
            }
        } else if let problem = row.job.torrentFilesProblem {
            Section {
                Label(problem.message, systemImage: "exclamationmark.triangle")
                    .accessibilityIdentifier("torrent.filesProblem")
                HStack {
                    Button("Locate…") { model.perform(.locate, on: [row.id]) }
                    Button("Download Again") { model.perform(.downloadAgain, on: [row.id]) }
                }
            }
        }
    }
}
