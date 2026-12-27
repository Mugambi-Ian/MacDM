import MacDMModels
import SwiftUI

struct CaptureSettingsView: View {
    let model: AppModel
    @State private var capture: CaptureSettingsModel
    @State private var portDraft: String
    @State private var confirmingRegenerate = false
    @State private var extensionMessage: String?
    @FocusState private var portFocused: Bool

    init(model: AppModel, control: any CaptureControlling) {
        self.model = model
        _capture = State(initialValue: CaptureSettingsModel(app: model, control: control))
        _portDraft = State(initialValue: String(model.settings.captureAPIPort))
    }

    var body: some View {
        Form {
            integration
            pairing
            browsers
            CaptureBrowserSetupSlot(model: model)
            clipboard
            files
            SiteListSection(title: "Allowed Sites", list: \.captureAllowedSites, model: model, capture: capture,
                            note: "If this list is not empty, browsers capture only from these sites. Copied links from them are offered whatever their type.")
            SiteListSection(title: "Blocked Sites", list: \.captureBlockedSites, model: model, capture: capture,
                            note: "Never captured. An entry also covers its subdomains.")
        }
        .formStyle(.grouped)
        .task {
            // Browsers connect while the tab is open.
            repeat {
                await capture.refresh()
                try? await Task.sleep(for: .seconds(3))
            } while !Task.isCancelled
        }
        .onDisappear {
            savePort()
            capture.hide()
        }
    }

    private var integration: some View {
        Section("Browser Integration") {
            Toggle("Accept downloads from browsers",
                   isOn: Binding(get: { model.settings.captureAPIEnabled },
                                 set: { on in Task { await capture.setEnabled(on) } }))
            LabeledContent("Status") { Text(capture.statusText) }
            VStack(alignment: .trailing, spacing: 4) {
                LabeledContent("Port") {
                    TextField("Port", text: $portDraft)
                        .labelsHidden()
                        .multilineTextAlignment(.trailing)
                        .frame(width: 80)
                        .focused($portFocused)
                        .onSubmit(savePort)
                }
                if let message = capture.portMessage { WarningText(text: Text(message)) }
            }
            .onChange(of: portFocused) { if !portFocused { savePort() } }
            .onChange(of: model.settings.captureAPIPort) { portDraft = String(model.settings.captureAPIPort) }
        }
    }

    private func savePort() {
        let text = portDraft
        guard text != String(model.settings.captureAPIPort) else { return }
        Task { await capture.commitPort(text) }
    }

    private var pairing: some View {
        Section {
            LabeledContent("Pairing token") {
                HStack {
                    Text(capture.shownToken)
                        .font(.body.monospaced())
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .textSelection(.enabled)
                        .accessibilityLabel("Pairing token")
                        .accessibilityValue(capture.revealsToken ? Text(capture.shownToken) : Text("Hidden"))
                    Button(capture.revealsToken ? "Hide" : "Show") { capture.toggleReveal() }
                        .accessibilityLabel(capture.revealsToken ? "Hide pairing token" : "Show pairing token")
                        .disabled(capture.token == nil)
                }
            }
            HStack {
                Button("Copy Pairing Token") { Task { await capture.copyToken() } }
                Button("Regenerate Token…") { confirmingRegenerate = true }
            }
            .disabled(capture.token == nil)
            .confirmationDialog("Make a new pairing token?", isPresented: $confirmingRegenerate) {
                Button("Regenerate Token", role: .destructive) { Task { await capture.regenerate() } }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("Every paired browser stops working until you paste the new token into its extension.")
            }
        } footer: {
            Text(capture.tokenMessage ?? String(localized: "Paste it into the options page of the MacDM extension."))
        }
    }

    private var browsers: some View {
        Section {
            TimelineView(.periodic(from: .now, by: 30)) { context in
                VStack(spacing: 8) {
                    ForEach(CaptureSettingsModel.browsers + capture.otherBrowsers, id: \.self) { name in
                        LabeledContent {
                            Text(capture.lastSeenText(name, now: context.date))
                        } label: {
                            Text(verbatim: name)
                        }
                        .accessibilityElement(children: .combine)
                    }
                }
            }
        } header: {
            Text("Browsers")
        } footer: {
            Text("A browser appears once its extension has the pairing token. Cookies are sent only if you turn on “Send cookies with captured downloads” in the extension’s options. MacDM keeps them with its passwords, not in the download list.")
        }
    }

    private var clipboard: some View {
        Section {
            Toggle("Watch the clipboard for download links", isOn: model.setting(\.clipboardWatch))
            Toggle("Add copied links without asking", isOn: model.setting(\.clipboardAutoAdd))
                .disabled(!model.settings.clipboardWatch)
        } header: {
            Text("Clipboard")
        } footer: {
            Text("A link is offered when its file type is listed below or its site is allowed. Nothing is requested from the site until you accept. macOS may ask you to allow pasting. A magnet link without trackers looks like any other text to macOS, and MacDM doesn’t read text it can’t tell is a link. Those are offered only if you allow MacDM to read the pasteboard in System Settings.")
        }
    }

    private var files: some View {
        Section {
            VStack(alignment: .leading, spacing: 4) {
                Text("File types to capture")
                FileTypeTokenField(tokens: model.settings.captureExtensions) {
                    extensionMessage = capture.setExtensions($0)
                }
                if let extensionMessage { WarningText(text: Text(extensionMessage)) }
                if model.settings.captureExtensions.isEmpty {
                    WarningText("No file type is listed, so browsers take over no downloads.")
                }
            }
            Button("Restore Default File Types") {
                extensionMessage = capture.setExtensions(Settings.standardCaptureExtensions)
            }
            .disabled(model.settings.captureExtensions == Settings.standardCaptureExtensions)
            CommittedField(title: "Smallest file to capture (MiB)",
                           value: MinimumSizeInput.text(model.settings.captureMinimumSize),
                           prompt: Text("Any size")) { capture.setMinimumSize($0) }
        } header: {
            Text("What to Capture")
        }
    }
}

struct SiteListSection: View {
    let title: LocalizedStringKey
    let list: WritableKeyPath<Settings, [String]> & Sendable
    let model: AppModel
    let capture: CaptureSettingsModel
    let note: LocalizedStringKey

    @State private var draft = ""
    @State private var message: String?

    var body: some View {
        Section {
            let sites = model.settings[keyPath: list]
            let malformed = CaptureSettingsModel.malformed(sites)
            ForEach(sites, id: \.self) { site in
                VStack(alignment: .leading) {
                    HStack {
                        Text(verbatim: site).textSelection(.enabled)
                        Spacer()
                        Button("Remove \(site)", systemImage: "minus.circle") { capture.removeSite(site, from: list) }
                            .labelStyle(.iconOnly)
                            .buttonStyle(.borderless)
                    }
                    if malformed.contains(site) { WarningText("Not a host name, so it matches no site.") }
                }
            }
            HStack {
                TextField("Add a site", text: $draft, prompt: Text("example.com"))
                    .onSubmit(add)
                Button("Add", action: add)
                    .accessibilityLabel(Text("Add to \(Text(title))"))
                    .disabled(draft.trimmingCharacters(in: .whitespaces).isEmpty)
            }
            if let message { WarningText(text: Text(message)) }
            if list == \.captureBlockedSites, !capture.sitesInBothLists.isEmpty {
                WarningText(text: Text("Also allowed, but blocking wins: \(capture.sitesInBothLists.joined(separator: ", "))"))
            }
        } header: {
            Text(title)
        } footer: {
            Text(note)
        }
    }

    private func add() {
        let text = draft
        guard !text.trimmingCharacters(in: .whitespaces).isEmpty else { return }
        message = capture.addSites(text, to: list)
        // What was wrong stays in the field to be mended.
        draft = SiteInput.parse(text).invalid.joined(separator: " ")
    }
}
