import MacDMModels
import SwiftUI

/// Settings > Search: the sources the owner added. MacDM comes with none.
struct SearchSettingsView: View {
    @Bindable var model: SearchSettingsModel

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Torrent search asks only the sources listed here. Add the Torznab address of an indexer manager or tracker you use.")
                .font(.callout)
                .foregroundStyle(.secondary)
            List(model.sources, selection: $model.selection) { source in
                row(source)
            }
            .contextMenu(forSelectionType: SearchSource.ID.self) { ids in
                if let id = ids.first {
                    Button("Edit…") { model.presentEdit(id) }
                    Button("Remove…") { model.removal = model.sources.first { $0.id == id } }
                }
            } primaryAction: { ids in
                if let id = ids.first { model.presentEdit(id) }
            }
            .overlay {
                if model.sources.isEmpty { Text("No sources").foregroundStyle(.secondary) }
            }
            HStack {
                Button("Add Source…") { model.presentAdd() }
                Button("Edit…") { if let id = model.selection { model.presentEdit(id) } }
                    .disabled(model.selection == nil)
                Button("Remove…") { model.removal = model.sources.first { $0.id == model.selection } }
                    .disabled(model.selection == nil)
                Spacer()
                if let problem = model.problem {
                    Text(verbatim: problem).font(.caption).foregroundStyle(.red)
                }
            }
        }
        .padding(20)
        .task { await model.reload() }
        .sheet(item: $model.editor) { form in
            SearchSourceSheet(model: model, form: form)
        }
        .confirmationDialog(
            "Remove this search source?",
            isPresented: Binding(get: { model.removal != nil }, set: { if !$0 { model.removal = nil } }),
            presenting: model.removal
        ) { source in
            Button("Remove", role: .destructive) { Task { await model.remove(source) } }
        } message: { source in
            Text("“\(source.displayName)” and its saved key are deleted.")
        }
    }

    private func row(_ source: SearchSource) -> some View {
        HStack {
            Toggle("Enabled", isOn: Binding(
                get: { source.enabled },
                set: { enabled in Task { await model.setEnabled(enabled, source.id) } }))
                .labelsHidden()
                .accessibilityLabel(Text("Search \(source.displayName)"))
            VStack(alignment: .leading) {
                Text(verbatim: source.displayName)
                Text(verbatim: source.baseURL.absoluteString)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            Spacer()
            if model.keyed.contains(source.id) {
                Image(systemName: "key").foregroundStyle(.secondary)
                    .accessibilityLabel("API key saved")
            }
        }
    }
}

private struct SearchSourceSheet: View {
    let model: SearchSettingsModel
    @Bindable var form: SearchSourceForm
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: 0) {
            Form {
                TextField("Name", text: $form.name)
                TextField("Address", text: $form.address, prompt: Text("Torznab address"))
                    .autocorrectionDisabled()
                SecureField("API key", text: $form.key,
                            prompt: Text(form.hasStoredKey ? "Saved. Type to replace" : "Optional"))
                if form.hasStoredKey {
                    Toggle("Remove the saved key", isOn: $form.removesKey)
                    if form.dropsStoredKey {
                        Text("The address has changed, so the saved key will not be used. Type it again.")
                            .font(.caption)
                            .foregroundStyle(.orange)
                    }
                }
                HStack {
                    Button("Test") { Task { await model.test(form) } }
                        .disabled(!form.canSave || form.test == .checking)
                    switch form.test {
                    case .idle: EmptyView()
                    case .checking: ProgressView().controlSize(.small)
                    case .passed(let message): Label { Text(verbatim: message) } icon: { Image(systemName: "checkmark.circle") }
                    case .failed(let message):
                        Label { Text(verbatim: message) } icon: { Image(systemName: "exclamationmark.triangle") }
                            .foregroundStyle(.red)
                    }
                }
                if let problem = form.problem {
                    Text(verbatim: problem).font(.caption).foregroundStyle(.red)
                }
            }
            .formStyle(.grouped)
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button(form.isNew ? "Add" : "Save") { Task { await model.save(form) } }
                    .keyboardShortcut(.defaultAction)
                    .disabled(!form.canSave)
            }
            .padding([.horizontal, .bottom], 20)
        }
        .frame(width: 480)
        // A changed value has not been tested.
        .onChange(of: form.address) { form.test = .idle }
        .onChange(of: form.key) { form.test = .idle }
    }
}
