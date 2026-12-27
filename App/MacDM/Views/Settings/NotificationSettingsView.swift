import SwiftUI

struct NotificationSettingsView: View {
    let model: AppModel

    var body: some View {
        Form {
            if model.desktop?.notificationsDenied == true {
                Section {
                    Label("Notifications are turned off in System Settings", systemImage: "bell.slash")
                }
            }
            Section {
                Toggle("When a download completes", isOn: model.setting(\.notifyOnComplete))
                Toggle("When a download fails", isOn: model.setting(\.notifyOnFailure))
                Toggle("When all downloads finish", isOn: model.setting(\.notifyWhenAllDone))
                Toggle("Play a sound", isOn: model.setting(\.playSound))
            }
            Section {
                Button("Open Notification Settings…") {
                    if let url = DesktopServices.notificationSettingsURL { model.system.open(url) }
                }
            }
        }
        .formStyle(.grouped)
        .task { await model.desktop?.refreshNotificationAuthorization() }
    }
}
