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
                        FolderLabel(path: model.settings.downloadDirectory)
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
                Picker("Remove completed downloads", selection: model.setting(\.removeCompletedAfterDays, in: SettingsRange.removeAfterDays)) {
                    ForEach(RemovalChoice.days(including: model.settings.removeCompletedAfterDays), id: \.self) {
                        Text(RemovalChoice.title($0)).tag($0)
                    }
                }
            }
            MenuBarAndLoginSettings(model: model)
        }
        .formStyle(.grouped)
        .fileImporter(isPresented: $choosingFolder, allowedContentTypes: [.folder]) { result in
            if case .success(let url) = result { model.setDownloadDirectory(url.path(percentEncoded: false)) }
        }
    }
}

enum RemovalChoice {
    /// A number of days that was set in another way stays on the list.
    static func days(including current: Int) -> [Int] { Set([0, 1, 7, 14, 30, 90, 365, current]).sorted() }

    static func title(_ days: Int) -> String {
        switch days {
        case 0: String(localized: "Never")
        case 1: String(localized: "After 1 day")
        default: String(localized: "After \(days) days")
        }
    }
}

struct MenuBarAndLoginSettings: View {
    let model: AppModel

    var body: some View {
        Section {
            Toggle("Launch at login", isOn: Binding(get: { model.settings.launchAtLogin },
                                                    set: { model.desktop?.setLaunchAtLogin($0) }))
            if let message = model.desktop?.loginItemMessage {
                Text(message)
                    .font(.callout)
                    .foregroundStyle(.red)
                    .textSelection(.enabled)
            }
            Toggle("Check for new versions automatically",
                   isOn: Binding(get: { model.settings.checkForUpdates }, set: { model.desktop?.setChecksForUpdates($0) }))
            Text("Once a day MacDM asks GitHub, where its releases are published, for the newest version number. Nothing about you or your downloads is sent, and nothing is installed.")
                .font(.callout)
                .foregroundStyle(.secondary)
            Toggle("Show in menu bar", isOn: model.setting(\.showMenuBarItem))
            Toggle("Show speed in menu bar", isOn: model.setting(\.showSpeedInMenuBar))
                .disabled(!model.settings.showMenuBarItem)
        }
        .onAppear { model.desktop?.syncLoginItem() }
    }
}
