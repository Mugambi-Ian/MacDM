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
        case .rename, .newFolder, .renameFolder: !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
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
            if isName {
                TextField("Name", text: $text, prompt: prompt.kind == .newFolder ? Text("untitled folder") : nil)
                    .labelsHidden()
                    .accessibilityLabel("Name")
                    .onSubmit { if isValid { apply() } }
                if let note {
                    Text(note)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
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
                Button(confirmTitle) { apply() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(!isValid)
            }
        }
        .textFieldStyle(.roundedBorder)
        .padding(20)
        .frame(width: 420)
        .onAppear {
            switch prompt.kind {
            case .rename: text = prompt.ids.first.flatMap { model.boxes[$0]?.row.job.name } ?? ""
            case .renameFolder: text = prompt.folder.map { ($0 as NSString).lastPathComponent } ?? ""
            default: break
            }
        }
    }

    private var isName: Bool { [.rename, .newFolder, .renameFolder].contains(prompt.kind) }

    /// What else happens, under the field.
    private var note: String? {
        switch prompt.kind {
        case .newFolder: prompt.folder.map { String(localized: "In “\(FolderLabel.name($0))”.") }
        case .renameFolder: String(localized: "Everything in the folder goes with it. Downloads that are running there stop for a moment and then go on.")
        default: nil
        }
    }

    private var title: LocalizedStringKey {
        switch prompt.kind {
        case .updateLink: "Update Link"
        case .addMirror: "Add Mirror"
        case .speedLimit: "Speed Limit"
        case .uploadLimit: "Upload Limit"
        case .rename: "Rename"
        case .newFolder: "New Folder"
        case .renameFolder: "Rename Folder"
        case .torrentFiles: "Choose Files"
        case .verify: "Verify Checksum"
        }
    }

    /// The button says what it does where one word says it.
    private var confirmTitle: LocalizedStringKey {
        switch prompt.kind {
        case .rename, .renameFolder: "Rename"
        case .newFolder: "Create"
        default: "OK"
        }
    }

    private func apply() {
        let name = text
        if let folder = prompt.folder {
            switch prompt.kind {
            case .newFolder: Task { await model.makeFolder(in: folder, named: name) }
            case .renameFolder: Task { await model.renameFolder(folder, to: name) }
            default: break
            }
            return dismiss()
        }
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
        case .rename:
            Task { await model.rename(id, to: name) }
        case .torrentFiles, .verify, .newFolder, .renameFolder: break
        }
        dismiss()
    }
}
