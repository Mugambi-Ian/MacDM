import SwiftUI

/// The Settings window (spec/05 section 10).
struct SettingsView: View {
    let model: AppModel

    var body: some View {
        TabView {
            Tab("General", systemImage: "gearshape") { GeneralSettingsView(model: model) }
            Tab("Downloads", systemImage: "bolt") { DownloadsSettingsView(model: model) }
            Tab("Speed & Schedule", systemImage: "calendar.badge.clock") { SpeedScheduleSettingsView(model: model) }
            Tab("Capture", systemImage: "link") { CaptureSettingsView(model: model, control: CaptureSettingsServices.control) }
            Tab("Notifications", systemImage: "bell") { NotificationSettingsView(model: model) }
            Tab("After Download", systemImage: "checkmark.seal") { AfterDownloadSettingsView(model: model) }
            Tab("Video", systemImage: "play.rectangle") { VideoSettingsView() }
            Tab("HyperDM", systemImage: "square.and.arrow.down.on.square") { HyperDMSettingsView(model: model) }
            Tab("Advanced", systemImage: "wrench.and.screwdriver") { AdvancedSettingsView(model: model) }
        }
        .frame(width: 660, height: 500)
    }
}
