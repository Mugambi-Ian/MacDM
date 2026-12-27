import MacDMModels
import SwiftUI
import UniformTypeIdentifiers

struct GeneralSettingsView: View {
    let model: AppModel
    @State private var choosingFolder = false

    var body: some View {
        Form {
            Section {
                LabeledContent("Download folder") {
                    HStack {
                        PathControl(path: model.settings.downloadDirectory)
                        Button("Choose…") { choosingFolder = true }
                    }
                }
                Picker("When a file already exists", selection: model.setting(\.duplicatePolicy)) {
                    Text("Add a number to the name").tag(DuplicatePolicy.number)
                    Text("Replace the file").tag(DuplicatePolicy.overwrite)
                    Text("Skip the download").tag(DuplicatePolicy.skip)
                    Text("Ask each time").tag(DuplicatePolicy.ask)
                }
                Toggle("Sort into category folders", isOn: model.setting(\.sortIntoCategoryFolders))
            }
            Section {
                Toggle("Compact rows", isOn: model.setting(\.compactRows))
                Toggle("Keep running when the window closes", isOn: model.setting(\.keepRunningWhenWindowCloses))
                Stepper(value: model.setting(\.removeCompletedAfterDays, in: SettingsRange.removeAfterDays),
                        in: SettingsRange.removeAfterDays) {
                    LabeledContent("Remove completed downloads") { Text(removalText) }
                }
            }
            MenuBarAndLoginSettings()
        }
        .formStyle(.grouped)
        .fileImporter(isPresented: $choosingFolder, allowedContentTypes: [.folder]) { result in
            if case .success(let url) = result { model.setDownloadDirectory(url.path(percentEncoded: false)) }
        }
    }

    private var removalText: String {
        switch model.settings.removeCompletedAfterDays {
        case 0: String(localized: "Never")
        case 1: String(localized: "After 1 day")
        case let days: String(localized: "After \(days) days")
        }
    }
}

/// WP10 puts launch at login and the menu bar toggles here.
struct MenuBarAndLoginSettings: View {
    var body: some View { EmptyView() }
}
