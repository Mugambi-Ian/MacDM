import MacDMModels
import SwiftUI
import UniformTypeIdentifiers

struct AddSheet: View {
    let model: AppModel
    @State private var form: AddForm
    @State private var links: AttributedString
    @State private var linkSelection = AttributedTextSelection()
    @State private var choosingFolder = false
    @State private var showAdvanced = false
    @State private var submitting = false
    @AppStorage(RecentFolders.key) private var recentFolders = ""
    @Environment(\.dismiss) private var dismiss

    init(model: AppModel, request: AddRequest) {
        self.model = model
        let form = AddForm(request: request, defaultDirectory: model.settings.downloadDirectory)
        _form = State(initialValue: form)
        _links = State(initialValue: AttributedString(form.linkText))
    }

    var body: some View {
        VStack(spacing: 0) {
            Form {
                linkSection
                destinationSection
                advancedSection
            }
            .formStyle(.grouped)
            Divider()
            buttons
                .padding(16)
        }
        .frame(width: 540, height: showAdvanced ? 640 : 520)
        .onChange(of: String(links.characters)) { _, text in
            form.linkText = text
            form.duplicates = []
            form.rejection = nil
            underlineInvalidLines()
        }
        .onAppear(perform: underlineInvalidLines)
        .task(id: form.probeTarget) { await form.runProbe(model.queue, settings: model.settings) }
        .fileImporter(isPresented: $choosingFolder, allowedContentTypes: [.folder]) { result in
            if case .success(let url) = result { choose(url.path(percentEncoded: false)) }
        }
    }

    // MARK: Sections

    private var linkSection: some View {
        Section("Links") {
            TextEditor(text: $links, selection: $linkSelection)
                .font(.body)
                .frame(height: 72)
                .accessibilityLabel("Links, one per line")
                .accessibilityIdentifier("add.links")
            if !form.invalidLines.isEmpty {
                Text("Not web links: \(form.invalidLines.prefix(3).joined(separator: ", "))")
                    .font(.caption)
                    .foregroundStyle(.red)
                    .lineLimit(2)
            }
            if form.wasDownloadedBefore, !form.duplicates.isEmpty {
                Text("You downloaded this before, so MacDM left it to your browser. “Download Again” gets another copy with MacDM; cancel it in the browser if you don’t need both.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            probeStatus
            if form.sendsBrowserSecrets {
                Text("The cookies your browser handed over are sent with this download.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            if form.urls.count > 1 {
                Picker("Treat extra lines as", selection: $form.asMirrors) {
                    Text("Separate downloads").tag(false)
                    Text("Mirrors of the first").tag(true)
                }
                .pickerStyle(.segmented)
                .accessibilityIdentifier("add.mirrorMode")
            }
        }
    }

    @ViewBuilder private var probeStatus: some View {
        let urls = form.urls
        if urls.count > AddForm.probeListLimit && !form.mirrorMode {
            VStack(alignment: .leading) {
                Text("\(urls.count) links")
                ForEach(urls.prefix(5), id: \.self) { url in
                    Text(url.absoluteString).lineLimit(1).truncationMode(.middle)
                }
            }
            .font(.caption)
            .foregroundStyle(.secondary)
        } else {
            switch form.probe {
            case .idle where form.offersCheck:
                HStack {
                    Text("This link came from another app or a web page. It has not been contacted.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("Check Link") { form.mayCheck = true }
                        .accessibilityIdentifier("add.check")
                }
            case .idle: EmptyView()
            case .checking:
                HStack(spacing: 6) {
                    ProgressView().controlSize(.small)
                    Text("Checking the link…")
                }
                .font(.caption)
            case .result(let result):
                let size = result.total.map(Format.bytes) ?? String(localized: "Unknown size")
                let resume = result.isRanged ? String(localized: "Resume supported") : String(localized: "Resume not supported")
                Text(verbatim: "\(result.fileName) — \(size) — \(resume)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .accessibilityIdentifier("add.probe")
            case .stream(let stream):
                Text(verbatim: Self.describe(stream))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .accessibilityIdentifier("add.probe")
            case .failed(let message), .refused(let message):
                Label(message, systemImage: "exclamationmark.triangle")
                    .font(.caption)
                    .foregroundStyle(.red)
            }
        }
    }

    private static func describe(_ stream: AddForm.Stream) -> String {
        [stream.title ?? String(localized: "Video stream"),
         stream.height.map { String(localized: "\($0)p") },
         stream.duration.map { $0.formatted(.time(pattern: .hourMinuteSecond)) }]
            .compactMap(\.self).joined(separator: " — ")
    }

    private var destinationSection: some View {
        Section {
            LabeledContent("Save to") {
                HStack {
                    PathControl(path: form.directory)
                    Menu("Recent") {
                        ForEach(RecentFolders.list(recentFolders), id: \.self) { folder in
                            Button(folder) { form.directory = folder }
                        }
                    }
                    .fixedSize()
                    .disabled(recentFolders.isEmpty)
                    Button("Choose…") { choosingFolder = true }
                }
            }
            // The media sheet (spec/08 section 6) replaces Connections with its own rows.
            if form.isSingle {
                TextField("Name", text: $form.name, prompt: namePrompt)
            }
            Picker("Category", selection: $form.category) {
                Text("Automatic").tag(Category?.none)
                ForEach(Category.allCases, id: \.self) { Text($0.title).tag(Category?.some($0)) }
            }
            Picker("Connections", selection: $form.connections) {
                ForEach(ConnectionChoice.all, id: \.self) { Text($0.title).tag($0) }
            }
            Toggle("Start immediately", isOn: $form.startImmediately)
                .toggleStyle(.checkbox)
        }
    }

    private var namePrompt: Text {
        if case .result(let result) = form.probe { Text(verbatim: result.fileName) } else { Text("From the server") }
    }

    private var advancedSection: some View {
        Section {
            DisclosureGroup("Advanced", isExpanded: $showAdvanced) {
                TextField("Referer", text: $form.referer)
                TextField("User-Agent", text: $form.userAgent)
                LabeledContent("Headers") {
                    VStack(alignment: .trailing) {
                        ForEach($form.headers) { $header in
                            HStack {
                                TextField("Header name", text: $header.name, prompt: Text("Name"))
                                TextField("Header value", text: $header.value, prompt: Text("Value"))
                                Button("Remove Header", systemImage: "minus.circle") {
                                    form.headers.removeAll { $0.id == header.id }
                                }
                                .labelStyle(.iconOnly)
                                .buttonStyle(.borderless)
                            }
                            .labelsHidden()
                        }
                        Button("Add Header") { form.headers.append(AddForm.Header()) }
                    }
                }
                SecureField("Cookie", text: $form.cookie)
                TextField("User name", text: $form.user)
                SecureField("Password", text: $form.password)
                SecureField("Authorization header", text: $form.authorizationHeader, prompt: Text("Raw header instead"))
                if form.isSingle, Features.verifiesChecksums {
                    TextField("SHA-256", text: $form.sha256)
                    if !form.isHashValid {
                        Text("A SHA-256 has 64 hexadecimal characters.").font(.caption).foregroundStyle(.red)
                    }
                }
                LabeledContent("Speed limit") {
                    HStack {
                        TextField("Speed limit", text: $form.speedLimit, prompt: Text("None"))
                            .labelsHidden()
                            .accessibilityLabel("Speed limit")
                            .frame(width: 100)
                        Picker("Unit", selection: $form.speedUnit) {
                            ForEach(SpeedUnit.allCases, id: \.self) { Text($0.title).tag($0) }
                        }
                        .labelsHidden()
                        .fixedSize()
                    }
                }
            }
        }
    }

    private var buttons: some View {
        HStack {
            if let first = form.duplicates.first {
                if form.duplicates.allSatisfy(\.completed) {
                    Text("Already downloaded.")
                } else {
                    Text("Already in your list.")
                }
                Button("Show") {
                    model.show(Set(form.duplicates.map(\.existing)))
                    dismiss()
                }
                .accessibilityHint(Text(first.draft.url.host() ?? ""))
                Button("Download Again") {
                    submit { await form.downloadAgain(model.queue) }
                }
            } else if let rejection = form.rejection {
                Text(rejection).foregroundStyle(.red).lineLimit(2)
            }
            Spacer()
            Button("Cancel", role: .cancel) { dismiss() }
                .keyboardShortcut(.cancelAction)
            Button("Add") {
                let drafts = form.drafts()
                submit { await form.submit(drafts, to: model.queue) }
            }
            .keyboardShortcut(.defaultAction)
            .disabled(!form.canAdd || submitting)
            .accessibilityIdentifier("add.confirm")
        }
    }

    // MARK: Actions

    private func submit(_ work: @escaping () async -> Bool) {
        submitting = true
        Task {
            if await work() {
                if form.directory != form.defaultDirectory {
                    recentFolders = RecentFolders.adding(form.directory, to: recentFolders)
                }
                dismiss()
            } else {
                links = AttributedString(form.linkText)
            }
            submitting = false
        }
    }

    private func choose(_ path: String) {
        form.directory = path.count > 1 && path.hasSuffix("/") ? String(path.dropLast()) : path
        recentFolders = RecentFolders.adding(form.directory, to: recentFolders)
    }

    private func underlineInvalidLines() {
        let invalid = Set(form.invalidLines)
        var styled = links
        styled.underlineStyle = nil
        styled.foregroundColor = nil
        var start = styled.startIndex
        while start < styled.endIndex {
            let end = styled.characters[start...].firstIndex(where: \.isNewline) ?? styled.endIndex
            if invalid.contains(String(styled.characters[start..<end]).trimmingCharacters(in: .whitespaces)) {
                styled[start..<end].underlineStyle = .single
                styled[start..<end].foregroundColor = .red
            }
            start = end < styled.endIndex ? styled.characters.index(after: end) : end
        }
        guard styled != links else { return }
        links.transform(updating: &linkSelection) { $0 = styled }
    }
}
