import MacDMModels
import SwiftUI

struct SpeedScheduleSettingsView: View {
    let model: AppModel

    var body: some View {
        Form {
            limits
            schedule
            bandwidth
            power
        }
        .formStyle(.grouped)
    }

    private var limits: some View {
        Section {
            Toggle("Limit download speed", isOn: Binding(get: { model.settings.limitEnabled },
                                                         set: { model.setLimitEnabled($0) }))
            SpeedField(title: "Speed limit for all downloads", bytesPerSecond: model.settings.globalLimit) {
                model.setStoredGlobalLimit($0)
            }
            SpeedField(title: "Default limit per download", bytesPerSecond: model.settings.defaultJobLimit) {
                model.setDefaultJobLimit($0)
            }
        } header: {
            Text("Speed Limits")
        } footer: {
            Text("While “Limit download speed” is on, its limit replaces the timed limits below. A download’s own limit replaces the default. 1 KB is 1,000 bytes.")
        }
    }

    private var schedule: some View {
        Section {
            ForEach(Array(model.settings.scheduleWindows.enumerated()), id: \.element.id) { index, window in
                WindowRow(model: model, list: \.scheduleWindows, window: window, number: index + 1,
                          overlapNote: "Downloads run during either.",
                          noDaysNote: "No day is selected, so this window allows no time.") { EmptyView() }
            }
            Button("Add Download Window", systemImage: "plus") { model.addScheduleWindow() }
            if WindowRules.allowsNoTime(model.settings.scheduleWindows) {
                WarningText("Downloads can never run. Select a day, or turn the window off.")
            }
        } header: {
            Text("Download Schedule")
        } footer: {
            VStack(alignment: .leading) {
                Text("With no window turned on, downloads may always run. Otherwise they run only inside a window, by this Mac’s clock. Equal start and end times mean 24 hours.")
                if let change = model.summary.nextScheduleChange {
                    let time = change.date.formatted(date: .omitted, time: .shortened)
                    Text(change.resumes ? "Downloads resume at \(time)." : "Downloads pause at \(time).")
                }
            }
        }
    }

    private var bandwidth: some View {
        Section {
            ForEach(Array(model.settings.bandwidthWindows.enumerated()), id: \.element.id) { index, window in
                WindowRow(model: model, list: \.bandwidthWindows, window: window, number: index + 1,
                          overlapNote: "The lower limit applies while both do.",
                          noDaysNote: "No day is selected, so this limit never applies.") {
                    SpeedField(title: "Limit", bytesPerSecond: window.limit, emptyMessage: "Enter a limit above 0.") { limit in
                        if let limit { model.editWindow(\.bandwidthWindows, window.id) { $0.limit = limit } }
                    }
                }
            }
            Button("Add Timed Limit", systemImage: "plus") { model.addBandwidthWindow() }
        } header: {
            Text("Timed Speed Limits")
        }
    }

    private var power: some View {
        Section {
            Toggle("Prevent sleep while downloading", isOn: model.setting(\.preventSleepWhileDownloading))
            Toggle("Pause on Low Data Mode networks", isOn: model.setting(\.pauseOnConstrainedNetwork))
            Toggle("Pause on hotspot and cellular networks", isOn: model.setting(\.pauseOnExpensiveNetwork))
        } header: {
            Text("Power and Network")
        } footer: {
            Text("The display may still sleep. A download that runs out of disk space waits, and starts again once there is room for the rest of it plus 100 MB.")
        }
    }
}
