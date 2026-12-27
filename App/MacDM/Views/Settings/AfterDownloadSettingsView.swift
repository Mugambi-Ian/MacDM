import MacDMModels
import SwiftUI

/// The After Download tab (spec/05 section 10, spec/09 sections 2 and 5 to 7).
struct AfterDownloadSettingsView: View {
    let model: AppModel
    @State private var state: AfterDownloadModel

    init(model: AppModel) {
        self.model = model
        _state = State(initialValue: AfterDownloadModel(app: model))
    }

    var body: some View {
        Form {
            verifyAndExtract
            afterwards
            command
            webhook
        }
        .formStyle(.grouped)
        .task { await state.lookForExtractor() }
        .sheet(item: $state.question) { CommandConfirmation(question: $0, state: state) }
    }

    @ViewBuilder private var verifyAndExtract: some View {
        Section {
            Toggle("Verify checksums", isOn: model.setting(\.verifyChecksums))
            Toggle("Extract archives automatically", isOn: model.setting(\.autoExtract))
            Picker("Archives after extracting", selection: model.setting(\.afterExtract)) {
                Text("Keep").tag(AfterExtract.keep)
                Text("Move to Trash").tag(AfterExtract.trash)
            }
            if let extractor = state.extractor {
                LabeledContent("Extractor") { Text(extractor).textSelection(.enabled) }
            }
            if state.sevenZip != .fine {
                Label("MacDM’s own copy of 7-Zip is missing or damaged. Install MacDM again to restore it: RAR archives need it.",
                      systemImage: "exclamationmark.triangle")
                    .fixedSize(horizontal: false, vertical: true)
            }
            if state.sevenZip == .missing {
                Text("Until then, 7-Zip from Homebrew can extract other kinds of archives, but not RAR.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                LabeledContent {
                    Button("Copy", systemImage: "doc.on.doc") { state.copyInstallCommand() }
                } label: {
                    Text(verbatim: AfterDownloadModel.installCommand).font(.body.monospaced()).textSelection(.enabled)
                }
            }
        }
    }

    @ViewBuilder private var afterwards: some View {
        Section {
            Picker("After each download", selection: model.setting(\.afterEachDownload)) {
                Text("Do nothing").tag(AfterEach.none)
                Text("Open the file").tag(AfterEach.open)
                Text("Show in Finder").tag(AfterEach.reveal)
            }
            Picker("After all downloads", selection: model.setting(\.afterAllDownloads)) {
                Text("Do nothing").tag(AfterAll.none)
                Text("Sleep").tag(AfterAll.sleep)
                Text("Shut Down").tag(AfterAll.shutDown)
                Text("Quit MacDM").tag(AfterAll.quit)
            }
        } footer: {
            Text("Applies once, then turns itself off.")
        }
    }

    @ViewBuilder private var command: some View {
        Section("Command") {
            CommittedField(title: "Command", value: model.settings.postCommand.text,
                           prompt: Text(verbatim: "echo \"$MACDM_FILE\"")) {
                state.setCommandText($0)
                return nil
            }
            .font(.body.monospaced())
            Toggle("Run after each download", isOn: Binding(get: { model.settings.postCommand.enabled },
                                                            set: { state.setCommandEnabled($0) }))
            Toggle("Also run when a download fails", isOn: model.setting(\.postCommand.runOnFailure))
                .disabled(!model.settings.postCommand.enabled)
            Button("Test") { state.requestTest() }
                .disabled(model.settings.postCommand.text.isEmpty || state.isTesting)
            if let output = state.commandOutput {
                Text(output).font(.callout.monospaced()).lineLimit(8).textSelection(.enabled)
            }
        }
    }

    @ViewBuilder private var webhook: some View {
        Section("Webhook") {
            CommittedField(title: "Address", value: state.webhookURL, prompt: Text(verbatim: "https://"),
                           isSecure: true) { state.setWebhookURL($0) }
            Toggle("Send a message when a download ends", isOn: model.setting(\.webhook.enabled))
                .disabled(!model.settings.webhook.hasURL)
            Button("Test") { Task { await state.testWebhook() } }
                .disabled(!model.settings.webhook.hasURL || state.isTesting)
            if let result = state.webhookResult {
                Text(result).font(.callout).textSelection(.enabled)
            }
        }
    }
}

/// Shows the whole command before it is allowed to run.
private struct CommandConfirmation: View {
    let question: AfterDownloadModel.CommandQuestion
    let state: AfterDownloadModel

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Let MacDM run this command?").font(.headline)
            ScrollView {
                Text(verbatim: question.text)
                    .font(.body.monospaced())
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(height: 140)
            Text("It runs with your own rights. Only allow a command you understand.")
                .font(.callout)
                .foregroundStyle(.secondary)
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { state.question = nil }
                    .keyboardShortcut(.cancelAction)
                Button("Run This Command") { Task { await state.confirm(question) } }
            }
        }
        .padding(20)
        .frame(width: 480)
    }
}
