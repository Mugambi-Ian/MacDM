import MacDMModels
import SwiftUI

enum SettingsTab: CaseIterable {
    case general, downloads, speed, capture, notifications, afterDownload, video, hyperDM, advanced

    static var shown: [SettingsTab] { allCases.filter { $0 != .video || Features.streamingVideo } }

    var title: LocalizedStringKey {
        switch self {
        case .general: "General"
        case .downloads: "Downloads"
        case .speed: "Speed & Schedule"
        case .capture: "Capture"
        case .notifications: "Notifications"
        case .afterDownload: "After Download"
        case .video: "Video"
        case .hyperDM: "HyperDM"
        case .advanced: "Advanced"
        }
    }

    var symbol: String {
        switch self {
        case .general: "gearshape"
        case .downloads: "bolt"
        case .speed: "calendar.badge.clock"
        case .capture: "link"
        case .notifications: "bell"
        case .afterDownload: "checkmark.seal"
        case .video: "play.rectangle"
        case .hyperDM: "square.and.arrow.down.on.square"
        case .advanced: "wrench.and.screwdriver"
        }
    }
}

/// The Settings window (spec/05 section 10).
struct SettingsView: View {
    let model: AppModel

    var body: some View {
        TabView {
            ForEach(SettingsTab.shown, id: \.self) { tab in
                Tab(tab.title, systemImage: tab.symbol) { content(tab) }
            }
        }
        .frame(width: 660, height: 500)
    }

    @ViewBuilder private func content(_ tab: SettingsTab) -> some View {
        switch tab {
        case .general: GeneralSettingsView(model: model)
        case .downloads: DownloadsSettingsView(model: model)
        case .speed: SpeedScheduleSettingsView(model: model)
        case .capture: CaptureSettingsView(model: model, control: CaptureSettingsServices.control)
        case .notifications: NotificationSettingsView(model: model)
        case .afterDownload: AfterDownloadSettingsView(model: model)
        case .video: VideoSettingsView()
        case .hyperDM: HyperDMSettingsView(model: model)
        case .advanced: AdvancedSettingsView(model: model)
        }
    }
}
