import MacDMModels
import MacDMPost
import SwiftUI
import UniformTypeIdentifiers

struct AddSheet: View {
    let model: AppModel
    @State private var form: AddForm
    @State private var links: AttributedString
    @State private var linkSelection = AttributedTextSelection()
    @State private var choosing: Choice?
    @State private var freeSpace: Int64?
    @State private var showAdvanced: Bool
    @State private var showFiles = true
    @State private var submitting = false
    @AppStorage(RecentFolders.key) private var recentFolders = ""
    @Environment(\.dismiss) private var dismiss

    private enum Choice { case folder, torrent }

    init(model: AppModel, request: AddRequest, showsAdvanced: Bool = false) {
        self.model = model
        let form = AddForm(request: request, defaultDirectory: model.settings.downloadDirectory)
        _form = State(initialValue: form)
        _showAdvanced = State(initialValue: showsAdvanced)
        _links = State(initialValue: AttributedString(form.linkText))
    }

    var body: some View {
        VStack(spacing: 0) {
            Form {
                linkSection
                if form.torrentURL != nil { torrentSection }
                destinationSection
                advancedSection
            }
            .formStyle(.grouped)
            Divider()
            buttons
                .padding(16)
        }
        .frame(width: 540, height: showAdvanced || form.torrentURL != nil ? 680 : 560)
        .onChange(of: String(links.characters)) { _, text in
            form.linkText = text
            form.duplicates = []
            form.rejection = nil
            underlineInvalidLines()
        }
        .onAppear(perform: underlineInvalidLines)
        .task(id: form.probeTarget) { await form.runProbe(model.queue) }
        .task(id: form.torrentLook) { await form.runTorrent(model.queue, existing: model.torrentJob) }
        .task(id: form.directory) { freeSpace = StatusBar.freeSpace(form.directory) }
        .onDisappear { form.torrent.close(model.queue) }
        .fileImporter(isPresented: Binding(get: { choosing != nil }, set: { if !$0 { choosing = nil } }),
                      allowedContentTypes: choosing == .torrent ? [.torrent] : [.folder]) { [choosing] result in
            guard case .success(let url) = result else { return }
            if choosing == .torrent {
                let lines = form.linkText.isEmpty ? url.absoluteString : form.linkText + "\n" + url.absoluteString
                links = AttributedString(lines)
            } else {
                choose(url.path(percentEncoded: false))
            }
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
            Button("Choose Torrent File…") { choosing = .torrent }
                .controlSize(.small)
            if !form.invalidLines.isEmpty {
                Text("Not web or magnet links: \(form.invalidLines.prefix(3).joined(separator: ", "))")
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
            case .failed(let message), .refused(let message):
                Label(message, systemImage: "exclamationmark.triangle")
                    .font(.caption)
                    .foregroundStyle(.red)
            }
        }
    }

    private var torrentSection: some View {
        Section("Torrent") {
            let torrent = form.torrent
            if let name = torrent.name {
                LabeledContent("Name") { Text(name).lineLimit(2).textSelection(.enabled) }
            }
            if let total = torrent.totalBytes {
                LabeledContent("Total size") { Text(Format.bytes(total)).monospacedDigit() }
            }
            switch torrent.status {
            case .idle, .ready: EmptyView()
            case .reading: busy("Reading the torrent…")
            case .nameOnly:
                HStack {
                    Text("This link came from another app or a web page. Nobody has been asked about it. MacDM can ask peers and trackers for its files now, or when it starts.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("Get Information") { form.mayCheck = true }
                        .accessibilityIdentifier("add.getInformation")
                }
            case .gettingInformation:
                busy("Getting torrent information… You can add it without waiting.")
            case .failed(let message):
                Label(message, systemImage: "exclamationmark.triangle").font(.caption).foregroundStyle(.red)
            }
            if torrent.existing != nil {
                Text("This torrent is already in your list. You can add its trackers to the one you have.")
                    .font(.caption)
            } else if !torrent.files.files.isEmpty {
                DisclosureGroup("Files", isExpanded: $showFiles) {
                    TorrentFileList(files: torrent.files).frame(height: 170)
                }
                TorrentSelectionSummary(files: torrent.files)
                if let freeSpace, torrent.files.selectedBytes > freeSpace {
                    Label("Only \(Format.bytes(freeSpace)) are free on that disk.", systemImage: "exclamationmark.triangle")
                        .font(.caption)
                        .foregroundStyle(.red)
                }
            }
        }
        .onChange(of: form.torrent.files.files.count, initial: true) { _, count in showFiles = count > 1 }
    }

    private func busy(_ text: LocalizedStringKey) -> some View {
        HStack(spacing: 6) {
            ProgressView().controlSize(.small)
            Text(text)
        }
        .font(.caption)
    }

    private var destinationSection: some View {
        Section {
            LabeledContent("Save to") {
                HStack {
                    FolderLabel(path: form.directory)
                    Menu("Recent") {
                        ForEach(RecentFolders.list(recentFolders), id: \.self) { folder in
                            Button(folder) { form.directory = folder }
                        }
                    }
                    .fixedSize()
                    .disabled(recentFolders.isEmpty)
                    Button("Choose…") { choosing = .folder }
                }
            }
            if form.isSingle {
                TextField("Name", text: $form.name, prompt: namePrompt)
            }
            Picker("Category", selection: $form.category) {
                Text("Automatic").tag(Category?.none)
                ForEach(Category.allCases, id: \.self) { Text($0.title).tag(Category?.some($0)) }
            }
            if form.torrentURL == nil {
                Picker("Connections", selection: $form.connections) {
                    ForEach(ConnectionChoice.all, id: \.self) { Text($0.title).tag($0) }
                }
            }
            Toggle("Start immediately", isOn: $form.startImmediately)
                .toggleStyle(.checkbox)
            if form.torrentURL != nil {
                Toggle("Add to the top of the queue", isOn: $form.addToTop)
                    .toggleStyle(.checkbox)
            }
        }
    }

    private var namePrompt: Text {
        if case .result(let result) = form.probe { return Text(verbatim: result.fileName) }
        if form.torrentURL != nil { return form.torrent.name.map { Text(verbatim: $0) } ?? Text("From the torrent") }
        return Text("From the server")
    }

    private var advancedSection: some View {
        Section {
            // The fields are rows of their own, so that the form lays them out like the others.
            DisclosureGroup("Advanced", isExpanded: $showAdvanced) { EmptyView() }
            if showAdvanced {
                if form.torrentURL == nil {
                    connectionFields
                } else {
                    SeedingPicker(title: "Seeding", choice: Binding(
                        get: { form.torrent.seeding }, set: { form.torrent.seeding = $0 }))
                    Toggle("Skip the hash check", isOn: Binding(
                        get: { form.torrent.skipsCheck }, set: { form.torrent.skipsCheck = $0 }))
                        .toggleStyle(.checkbox)
                    Label("Files that are there already are taken as they are. If they are damaged or incomplete, you may share bad data.",
                          systemImage: "exclamationmark.triangle")
                        .font(.caption)
                        .foregroundStyle(.secondary)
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

    @ViewBuilder private var connectionFields: some View {
        TextField("Referer", text: $form.referer, prompt: Text("None"))
        TextField("User-Agent", text: $form.userAgent, prompt: Text("Default"))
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
        SecureField("Cookie", text: $form.cookie, prompt: Text("None"))
        TextField("User name", text: $form.user, prompt: Text("None"))
        SecureField("Password", text: $form.password, prompt: Text("None"))
        SecureField("Authorization header", text: $form.authorizationHeader, prompt: Text("Raw header instead"))
        if form.isSingle, Checksum.isActive(model.settings) {
            TextField("SHA-256", text: $form.sha256, prompt: Text("None"))
            if !form.isHashValid {
                Text("A SHA-256 has 64 hexadecimal characters.").font(.caption).foregroundStyle(.red)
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
                if form.torrentURL == nil {
                    Button("Download Again") {
                        submit { await form.downloadAgain(model.queue) }
                    }
                }
            } else if let rejection = form.rejection {
                Text(rejection).foregroundStyle(.red).lineLimit(2)
            }
            Spacer()
            Button("Cancel", role: .cancel) { dismiss() }
                .keyboardShortcut(.cancelAction)
            Button(form.torrent.existing == nil ? "Add" : "Add Its Trackers") {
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
