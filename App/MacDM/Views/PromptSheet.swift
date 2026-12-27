import MacDMModels
import SwiftUI

/// Update Link, Add Mirror, and a custom speed limit. "Choose Files…" and "Verify Checksum…" have
/// sheets of their own, which it shows.
struct PromptSheet: View {
    let model: AppModel
    let prompt: Prompt
    @Environment(\.dismiss) private var dismiss
    @State private var text = ""
    @State private var unit = SpeedUnit.kilobytes

    private var url: URL? {
        URL(string: text.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isWebURL ? $0 : nil }
    }

    private var isValid: Bool {
        switch prompt.kind {
        case .speedLimit, .uploadLimit: unit.bytesPerSecond(text) != nil
        case .renameTorrent: !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        default: url != nil
        }
    }

    var body: some View {
        if let id = prompt.ids.first, let job = model.boxes[id]?.row.job, prompt.kind == .torrentFiles {
            TorrentFilesSheet(model: model, id: job.id)
        } else if let id = prompt.ids.first, let job = model.boxes[id]?.row.job, prompt.kind == .verify, let path = job.finalPath {
            VerifyChecksumSheet(file: URL(filePath: path), expected: job.expectedSHA256 ?? "") { model.copy($0) }
        } else {
            form
        }
    }

    private var form: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(title).font(.headline)
            if prompt.kind == .renameTorrent {
                TextField("Name", text: $text)
                    .labelsHidden()
                    .accessibilityLabel("Name")
            } else if prompt.kind == .speedLimit || prompt.kind == .uploadLimit {
                HStack {
                    TextField(title, text: $text, prompt: Text("None"))
                        .labelsHidden()
                    Picker("Unit", selection: $unit) {
                        ForEach(SpeedUnit.allCases, id: \.self) { Text($0.title).tag($0) }
                    }
                    .labelsHidden()
                    .fixedSize()
                }
                Text(prompt.kind == .speedLimit ? "Replaces the default limit in Settings > Speed & Schedule."
                                                : "The upload limit in Settings > Torrents still applies.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            } else {
                TextField("Link", text: $text, prompt: Text(verbatim: "https://"))
                    .labelsHidden()
                    .accessibilityLabel("Link")
            }
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("OK") { apply() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(!isValid)
            }
        }
        .textFieldStyle(.roundedBorder)
        .padding(20)
        .frame(width: 420)
        .onAppear {
            if prompt.kind == .renameTorrent { text = prompt.ids.first.flatMap { model.boxes[$0]?.row.job.name } ?? "" }
        }
    }

    private var title: LocalizedStringKey {
        switch prompt.kind {
        case .updateLink: "Update Link"
        case .addMirror: "Add Mirror"
        case .speedLimit: "Speed Limit"
        case .uploadLimit: "Upload Limit"
        case .renameTorrent: "Rename"
        case .torrentFiles: "Choose Files"
        case .verify: "Verify Checksum"
        }
    }

    private func apply() {
        guard let id = prompt.ids.first else { return }
        switch prompt.kind {
        case .updateLink:
            if let url { Task { await model.updateLink(id, url) } }
        case .addMirror:
            if let url { model.addMirror(id, url) }
        case .speedLimit:
            model.update(prompt.ids, .speedLimit(unit.bytesPerSecond(text)))
        case .uploadLimit:
            let limit = unit.bytesPerSecond(text)
            model.changeOptions(prompt.ids) { $0.uploadLimit = limit }
        case .renameTorrent:
            let name = text
            Task { await model.changeFiles(orSay: String(localized: "The torrent could not be renamed")) { try await $0.renameTorrent(id, to: name) } }
        case .torrentFiles, .verify: break
        }
        dismiss()
    }
}
