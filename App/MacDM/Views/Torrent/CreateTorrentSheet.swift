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
            LabeledContent {
                HStack {
                    if let source = form.source {
                        FolderLabel(path: source.path(percentEncoded: false)).dimsWhenDisabled()
                    } else {
                        Text("Drop it here, or choose it").foregroundStyle(.secondary)
                    }
                    Button("Choose…") {
                        Task { if let url = await model.system.choose(FileChoice(kind: .any, prompt: String(localized: "Choose"))) { form.source = url } }
                    }
                    .accessibilityIdentifier("create.choose")
                }
            } label: {
                Text("File or folder").dimsWhenDisabled()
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
                    .dimsWhenDisabled()
                    .accessibilityIdentifier("create.summary")
            }
            Toggle(isOn: $form.includesHiddenFiles) { Text("Include hidden files").dimsWhenDisabled() }
        }
    }

    private var options: some View {
        Section {
            Picker(selection: $form.version) {
                ForEach([TorrentMetaVersion.hybrid, .v1, .v2], id: \.self) { Text(CreateTorrentForm.title($0)).tag($0) }
            } label: {
                Text("Version").dimsWhenDisabled()
                Text(CreateTorrentForm.note(form.version)).dimsWhenDisabled()
            }
            Picker(selection: $form.pieceLength) {
                Text("Automatic").tag(Int64?.none)
                ForEach(TorrentRecipe.pieceLengths, id: \.self) { Text(Format.pieceLength($0)).tag(Int64?.some($0)) }
            } label: {
                Text("Piece size").dimsWhenDisabled()
            }
        }
    }

    private var addresses: some View {
        Section {
            editor("Trackers", $form.trackers, height: 70,
                   note: "One in each line. An empty line begins the next group, which is asked when the one before does not answer.")
            editor("Web seeds", $form.webSeeds, height: 44,
                   note: "Addresses of the same files on a web server, one in each line.")
            Toggle(isOn: $form.isPrivate) {
                Text("Private").dimsWhenDisabled()
                Text("Peers come from the trackers only.").dimsWhenDisabled()
            }
        }
    }

    /// A placeholder does not dim, so there is none while the fields are disabled.
    private var none: Text? { form.state == .editing ? Text("None") : nil }

    private var details: some View {
        Section {
            TextField(text: $form.comment, prompt: none) { Text("Comment").dimsWhenDisabled() }
            TextField(text: $form.sourceTag, prompt: none) { Text("Source tag").dimsWhenDisabled() }
            Toggle(isOn: $form.startSeeding) { Text("Start seeding").dimsWhenDisabled() }
        }
    }

    private func editor(_ title: LocalizedStringKey, _ text: Binding<String>, height: Double, note: LocalizedStringKey) -> some View {
        HStack(alignment: .top) {
            Text(title)
            Spacer()
            VStack(alignment: .leading, spacing: 4) {
                TextEditor(text: text)
                    .font(.body)
                    .autocorrectionDisabled()
                    .scrollContentBackground(.hidden)
                    .padding(4)
                    .background(Color(nsColor: .textBackgroundColor), in: .rect(cornerRadius: 6))
                    .overlay { RoundedRectangle(cornerRadius: 6).strokeBorder(.separator) }
                    .frame(height: height)
                    .accessibilityLabel(Text(title))
                Text(note).font(.caption).foregroundStyle(.secondary)
            }
            .frame(width: 330)
        }
        .dimsWhenDisabled()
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

/// A form dims its controls when it is disabled, but not their labels.
private struct DimsWhenDisabled: ViewModifier {
    @Environment(\.isEnabled) private var isEnabled

    func body(content: Content) -> some View { content.opacity(isEnabled ? 1 : 0.4) }
}

private extension View {
    func dimsWhenDisabled() -> some View { modifier(DimsWhenDisabled()) }
}
