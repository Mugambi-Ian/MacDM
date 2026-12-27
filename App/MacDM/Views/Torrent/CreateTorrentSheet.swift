import MacDMModels
import SwiftUI

/// File > Create Torrent…
struct CreateTorrentSheet: View {
    let model: AppModel
    @Bindable var form: CreateTorrentForm
    @State private var isTargeted = false
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: 0) {
            Form {
                source
                options
                addresses
                details
            }
            .formStyle(.grouped)
            .disabled(form.state != .editing)
            Divider()
            footer.padding(16)
        }
        .frame(width: 540, height: 640)
        .dropDestination(for: URL.self) { urls, _ in form.take(urls) } isTargeted: { isTargeted = $0 }
        .overlay { if isTargeted { Rectangle().strokeBorder(.tint, lineWidth: 3).allowsHitTesting(false) } }
        .task(id: form.subject) { await form.summarize() }
        .interactiveDismissDisabled(form.isCreating)
        .accessibilityIdentifier("create")
    }

    private var source: some View {
        Section {
            LabeledContent("File or folder") {
                HStack {
                    if let source = form.source {
                        FolderLabel(path: source.path(percentEncoded: false))
                    } else {
                        Text("Drop it here, or choose it").foregroundStyle(.secondary)
                    }
                    Button("Choose…") {
                        Task { if let url = await model.system.choose(FileChoice(kind: .any, prompt: String(localized: "Choose"))) { form.source = url } }
                    }
                    .accessibilityIdentifier("create.choose")
                }
            }
            if form.isSummarizing {
                HStack(spacing: 6) {
                    ProgressView().controlSize(.small)
                    Text("Counting the files…")
                }
                .font(.caption)
            } else if let summary = form.summary {
                Text("Files: \(summary.fileCount), size: \(Format.bytes(summary.totalBytes)), pieces: \(summary.pieceCount) of \(Format.pieceLength(summary.pieceLength))")
                    .font(.caption)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("create.summary")
            }
            Toggle("Include hidden files", isOn: $form.includesHiddenFiles)
        }
    }

    private var options: some View {
        Section {
            Picker("Version", selection: $form.version) {
                ForEach([TorrentMetaVersion.hybrid, .v1, .v2], id: \.self) { Text(CreateTorrentForm.title($0)).tag($0) }
            }
            Text(CreateTorrentForm.note(form.version)).font(.caption).foregroundStyle(.secondary)
            Picker("Piece size", selection: $form.pieceLength) {
                Text("Automatic").tag(Int64?.none)
                ForEach(TorrentRecipe.pieceLengths, id: \.self) { Text(Format.pieceLength($0)).tag(Int64?.some($0)) }
            }
        }
    }

    private var addresses: some View {
        Section {
            editor("Trackers", $form.trackers, height: 70)
            Text("One in each line. An empty line begins the next group, which is asked when the one before does not answer.")
                .font(.caption).foregroundStyle(.secondary)
            editor("Web seeds", $form.webSeeds, height: 44)
            Text("Addresses of the same files on a web server, one in each line.")
                .font(.caption).foregroundStyle(.secondary)
            Toggle("Private", isOn: $form.isPrivate)
            Text("Peers come from the trackers only.").font(.caption).foregroundStyle(.secondary)
        }
    }

    private var details: some View {
        Section {
            TextField("Comment", text: $form.comment, prompt: Text("None"))
            TextField("Source tag", text: $form.sourceTag, prompt: Text("None"))
            Toggle("Start seeding", isOn: $form.startSeeding)
        }
    }

    private func editor(_ title: LocalizedStringKey, _ text: Binding<String>, height: Double) -> some View {
        LabeledContent(title) {
            TextEditor(text: text)
                .font(.body)
                .multilineTextAlignment(.leading)
                .autocorrectionDisabled()
                .scrollContentBackground(.hidden)
                .padding(4)
                .background(Color(nsColor: .textBackgroundColor), in: .rect(cornerRadius: 6))
                .overlay { RoundedRectangle(cornerRadius: 6).strokeBorder(.separator) }
                .frame(width: 330, height: height)
                .accessibilityLabel(Text(title))
        }
    }

    private var footer: some View {
        HStack {
            switch form.state {
            case .editing:
                if let problem = form.problem {
                    Label(problem, systemImage: "exclamationmark.triangle").foregroundStyle(.red).lineLimit(3)
                }
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("Create…") {
                    Task { if let output = await model.system.chooseOutput(form.fileName) { form.create(output) } }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(!form.canCreate)
                .accessibilityIdentifier("create.confirm")
            case .creating(let fraction):
                ProgressView(value: fraction) { Text("Reading the files…") }
                    .accessibilityValue(Format.percent(fraction))
                Text(Format.percent(fraction)).monospacedDigit().accessibilityHidden(true)
                Button("Cancel", role: .cancel) { form.cancel() }
                    .keyboardShortcut(.cancelAction)
            case .done(let file, let seeds):
                Label(seeds ? "The torrent file is ready, and MacDM is seeding it." : "The torrent file is ready.", systemImage: "checkmark.circle")
                Spacer()
                Button("Show in Finder") { model.system.reveal([file]) }
                Button("Done") { dismiss() }
                    .keyboardShortcut(.defaultAction)
            }
        }
    }
}
