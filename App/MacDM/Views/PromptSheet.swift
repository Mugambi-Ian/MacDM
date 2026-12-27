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
        prompt.kind == .speedLimit ? unit.bytesPerSecond(text) != nil : url != nil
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
            if prompt.kind == .speedLimit {
                HStack {
                    TextField("Speed limit", text: $text)
                        .labelsHidden()
                    Picker("Unit", selection: $unit) {
                        ForEach(SpeedUnit.allCases, id: \.self) { Text($0.title).tag($0) }
                    }
                    .labelsHidden()
                    .fixedSize()
                }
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
    }

    private var title: LocalizedStringKey {
        switch prompt.kind {
        case .updateLink: "Update Link"
        case .addMirror: "Add Mirror"
        case .speedLimit: "Speed Limit"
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
        case .torrentFiles, .verify: break
        }
        dismiss()
    }
}
