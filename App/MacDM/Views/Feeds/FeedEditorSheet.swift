import MacDMModels
import SwiftUI
import UniformTypeIdentifiers

/// Add or edit a feed (spec/10 section 5.3).
struct FeedEditorSheet: View {
    let model: FeedsModel
    @Bindable var form: FeedForm
    @State private var choosingFolder = false
    @State private var saving = false

    var body: some View {
        VStack(spacing: 0) {
            Form {
                feedSection
                downloadSection
                filterSection
                destinationSection
            }
            .formStyle(.grouped)
            Divider()
            buttons.padding(16)
        }
        .frame(width: 540, height: 640)
        .task(id: form.link) {
            // A short pause, so that typing does not send a request per letter.
            do { try await Task.sleep(for: .milliseconds(600)) } catch { return }
            await form.check(with: model.controller)
        }
        .fileImporter(isPresented: $choosingFolder, allowedContentTypes: [.folder]) { result in
            if case .success(let url) = result { form.directory = url.path(percentEncoded: false) }
        }
    }

    private var feedSection: some View {
        Section {
            TextField("Feed link", text: $form.link, prompt: Text(verbatim: "https://"))
                .accessibilityIdentifier("feed.link")
            testStatus
            TextField("Title", text: $form.title, prompt: Text("From the feed"))
            Picker("Check every", selection: $form.interval) {
                ForEach(form.intervalChoices, id: \.self) { minutes in
                    Text(Duration.seconds(minutes * 60).formatted(.units(allowed: [.hours, .minutes], width: .wide)))
                        .tag(minutes)
                }
            }
        }
    }

    @ViewBuilder private var testStatus: some View {
        switch form.test {
        case .idle: EmptyView()
        case .checking:
            HStack(spacing: 6) {
                ProgressView().controlSize(.small)
                Text("Checking the feed…")
            }
            .font(.caption)
        case .passed(let title, let count):
            Text("\(title) — \(count) items")
                .font(.caption)
                .foregroundStyle(.secondary)
        case .failed(let message):
            Label(message, systemImage: "exclamationmark.triangle")
                .font(.caption)
                .foregroundStyle(.red)
        }
    }

    private var downloadSection: some View {
        Section {
            Toggle("Download new items automatically", isOn: $form.autoDownload)
            if form.isNew {
                Toggle("Download existing items", isOn: $form.downloadExisting)
                if form.downloadExisting {
                    Stepper("Newest \(form.newest)", value: $form.newest, in: 1...100)
                }
            }
            Toggle("Limit each check", isOn: $form.limitsEachCheck)
            if form.limitsEachCheck {
                Stepper("Only the newest \(form.keepLatest)", value: $form.keepLatest, in: 1...100)
            }
            Toggle("Add paused", isOn: $form.startPaused)
        }
    }

    private var filterSection: some View {
        Section {
            LabeledContent("Include") { FeedTokenField(tokens: $form.include, label: String(localized: "Include")) }
            LabeledContent("Exclude") { FeedTokenField(tokens: $form.exclude, label: String(localized: "Exclude")) }
            if !form.invalidExpressions.isEmpty {
                Text("Not a valid regular expression: \(form.invalidExpressions.joined(separator: ", "))")
                    .font(.caption)
                    .foregroundStyle(.red)
            }
            TextField("At least (MB)", value: $form.minimumMegabytes, format: .number, prompt: Text("Any size"))
            TextField("At most (MB)", value: $form.maximumMegabytes, format: .number, prompt: Text("Any size"))
        } header: {
            Text("Filters")
        } footer: {
            Text("Press Return after each word. Write /…/ for a regular expression. Leave Include empty to match everything.")
        }
    }

    private var destinationSection: some View {
        Section {
            LabeledContent("Save to") {
                HStack {
                    if let directory = form.directory {
                        FolderLabel(path: directory)
                        Button("Use Default") { form.directory = nil }
                    } else {
                        Text("Default download folder").foregroundStyle(.secondary)
                    }
                    Button("Choose…") { choosingFolder = true }
                }
            }
            Toggle("Create a folder for this feed", isOn: $form.subfolder)
            Picker("Category", selection: $form.category) {
                Text("Automatic").tag(Category?.none)
                ForEach(Category.allCases, id: \.self) { Text($0.title).tag(Category?.some($0)) }
            }
        }
    }

    private var buttons: some View {
        HStack {
            Spacer()
            Button("Cancel", role: .cancel) { model.editor = nil }
                .keyboardShortcut(.cancelAction)
            Button(form.isNew ? "Add Feed" : "Save") {
                saving = true
                Task {
                    await model.save(form)
                    saving = false
                }
            }
            .keyboardShortcut(.defaultAction)
            .disabled(!form.canSave || saving)
            .accessibilityIdentifier("feed.save")
        }
    }
}
